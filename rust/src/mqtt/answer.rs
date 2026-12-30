//! Reads what the broker answers.
//!
//! rumqttc reads only the answer to the request to connect. It fails on others
//! that brokers send: an acknowledgement with a reason it does not know, and a
//! DISCONNECT that has a reason but no properties.

use std::fmt;

use bytes::BytesMut;
use rumqttc::v5::mqttbytes::{
    Error as DecodeError,
    v5::{ConnAck, DisconnectReasonCode, Packet, check},
};

/// More than any answer needs. The rest is properties, which are for people.
pub const LARGEST: u32 = 64 * 1024;

#[derive(Debug, PartialEq, Eq)]
pub enum Answer {
    /// To the request to connect.
    Connection(Box<ConnAck>),
    /// The same in the format of MQTT 3.1.1, from a broker without MQTT 5.
    OldConnection,
    /// To the value with this packet id.
    Value { id: u16, reason: Reason },
    /// To a ping.
    Pong,
    /// The broker closes the connection.
    Close(Reason),
    /// Nothing that a client gets that only publishes.
    Unexpected,
}

impl Answer {
    /// Takes the next answer, if it is complete.
    pub fn read(received: &mut BytesMut) -> Result<Option<Self>, DecodeError> {
        let length = match check(received.iter(), Some(LARGEST)) {
            Ok(header) => header.frame_length(),
            Err(DecodeError::InsufficientBytes(_)) => return Ok(None),
            Err(error) => return Err(error),
        };
        let mut packet = received.split_to(length);

        // The type, then the length, whose last byte is the first below 0x80.
        let mut bytes = packet.iter().copied();
        let kind = bytes.next();
        let _ = bytes.find(|byte| *byte < 0x80);
        let content: Vec<u8> = bytes.collect();

        let answer = match (kind, content.as_slice()) {
            // In MQTT 5 there is at least the length of the properties, too.
            (Some(0x20), [_, _]) => Self::OldConnection,
            (Some(0x20), _) => match Packet::read(&mut packet, None)? {
                Packet::ConnAck(answer) => Self::Connection(Box::new(answer)),
                _ => Self::Unexpected,
            },
            (Some(0x40), [high, low, rest @ ..]) => Self::Value {
                id: u16::from_be_bytes([*high, *low]),
                reason: Reason::first_of(rest),
            },
            (Some(0xD0), _) => Self::Pong,
            (Some(0xE0), rest) => Self::Close(Reason::first_of(rest)),
            _ => Self::Unexpected,
        };
        Ok(Some(answer))
    }
}

/// Why the broker answers what it answers.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Reason(u8);

impl Reason {
    /// Without a reason, there was no error.
    fn first_of(bytes: &[u8]) -> Self {
        Self(bytes.first().copied().unwrap_or(0))
    }

    pub const fn is_error(self) -> bool {
        self.0 >= 0x80
    }

    /// Whether the broker closes the connection because of a value. Values are
    /// all that is sent, so these reasons cannot mean anything else.
    pub fn is_about_a_value(self) -> bool {
        matches!(
            DisconnectReasonCode::try_from(self.0),
            Ok(DisconnectReasonCode::NotAuthorized
                | DisconnectReasonCode::TopicNameInvalid
                | DisconnectReasonCode::PacketTooLarge
                | DisconnectReasonCode::PayloadFormatInvalid
                | DisconnectReasonCode::RetainNotSupported
                | DisconnectReasonCode::QoSNotSupported)
        )
    }
}

impl fmt::Display for Reason {
    /// The name in MQTT 5, where a code means the same in every packet. rumqttc
    /// does not know all of them.
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match DisconnectReasonCode::try_from(self.0) {
            Ok(name) => write!(f, "{name:?}"),
            Err(_) => write!(f, "0x{:02X}", self.0),
        }
    }
}

#[cfg(test)]
mod tests {
    use bytes::BytesMut;

    use super::{Answer, DecodeError, Reason};

    fn read(bytes: &[u8]) -> Result<Option<Answer>, DecodeError> {
        Answer::read(&mut BytesMut::from(bytes))
    }

    #[test]
    fn reads_every_form_of_an_answer() {
        let value = |id, reason| Answer::Value {
            id,
            reason: Reason(reason),
        };
        for (bytes, expected) in [
            (&[0x40, 2, 1, 2][..], value(0x0102, 0)),
            (&[0x40, 3, 0, 1, 0x10], value(1, 0x10)),
            (&[0x40, 3, 0, 1, 0x95], value(1, 0x95)),
            (&[0x40, 4, 0, 1, 0x87, 0], value(1, 0x87)),
            (&[0xD0, 0], Answer::Pong),
            (&[0xE0, 0], Answer::Close(Reason(0))),
            (&[0xE0, 1, 0x8B], Answer::Close(Reason(0x8B))),
            (&[0xE0, 2, 0x87, 0], Answer::Close(Reason(0x87))),
            (&[0x20, 2, 0, 1], Answer::OldConnection),
            (&[0x90, 3, 0, 1, 0], Answer::Unexpected),
            (&[0x40, 1, 0], Answer::Unexpected),
        ] {
            assert_eq!(read(bytes).ok(), Some(Some(expected)), "{bytes:02X?}");
        }
        assert!(matches!(
            read(&[0x20, 3, 0, 0, 0]),
            Ok(Some(Answer::Connection(_)))
        ));
    }

    #[test]
    fn reads_an_answer_with_a_long_text() {
        // A user property of 200 bytes, so that the length takes two bytes.
        let mut bytes = vec![0x40, 0xCF, 0x01, 0, 7, 0x87, 0xCA, 0x01, 0x1F, 0, 199];
        bytes.extend([b'x'; 199]);
        let expected = Answer::Value {
            id: 7,
            reason: Reason(0x87),
        };
        assert_eq!(read(&bytes).ok(), Some(Some(expected)));
    }

    #[test]
    fn waits_for_the_rest_and_leaves_what_follows() -> Result<(), DecodeError> {
        let mut received = BytesMut::from(&[0xE0, 1][..]);
        assert_eq!(Answer::read(&mut received)?, None);
        received.extend([0x8B, 0xD0, 0, 0x40]);
        assert_eq!(
            Answer::read(&mut received)?,
            Some(Answer::Close(Reason(0x8B)))
        );
        assert_eq!(Answer::read(&mut received)?, Some(Answer::Pong));
        assert_eq!(Answer::read(&mut received)?, None);
        assert_eq!(received, [0x40][..]);
        Ok(())
    }

    #[test]
    fn does_not_wait_for_an_answer_that_is_too_large() {
        assert!(read(&[0x40, 0xFF, 0xFF, 0xFF, 0x7F]).is_err());
    }

    #[test]
    fn names_the_reason() {
        assert_eq!(Reason(0x95).to_string(), "PacketTooLarge");
        assert_eq!(Reason(0x91).to_string(), "0x91");
    }
}
