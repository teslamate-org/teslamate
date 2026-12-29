//! What still has to reach the broker. These are the delivery rules, without
//! network or clock.
//!
//! Every topic holds a state, so only its newest value counts. The outbox
//! therefore grows with the number of topics, not with the number of values,
//! and needs no limit.

use std::{
    collections::VecDeque,
    sync::{Mutex, MutexGuard, PoisonError},
};

use tokio::sync::Notify;

use super::Retain;

/// No `Debug`: the value can be the position of the car, which does not
/// belong in a log.
#[derive(Clone)]
pub struct Message {
    pub value: String,
    pub retain: Retain,
}

/// Shared by the publishers, which put values in, and the connection, which
/// takes them out. It outlives every connection.
#[derive(Default)]
pub struct Outbox {
    values: Mutex<Values>,
    changed: Notify,
}

impl Outbox {
    /// Replaces the value of the topic that is still waiting. Never waits for
    /// the broker.
    pub fn put(&self, topic: String, message: Message) {
        self.values().put(topic, message);
        self.changed.notify_one();
    }

    /// Waits for a value that can be sent. From then on it is in flight.
    pub async fn next(&self) -> (String, Message) {
        loop {
            let next = self.values().take();
            if let Some(next) = next {
                return next;
            }
            // Keeps a notification that came before the call.
            self.changed.notified().await;
        }
    }

    /// The broker answered to the value in flight, so it is done, whether the
    /// broker took or refused it: sending it again would not change the answer.
    pub fn settle(&self, topic: &str) {
        self.values().settle(topic);
        self.changed.notify_one();
    }

    /// Nothing is in flight any more: what the broker did not answer to has to
    /// be sent again.
    pub fn connection_lost(&self) {
        self.values().connection_lost();
    }

    /// A panic elsewhere cannot leave the values half changed, as no call is
    /// made while they are locked. So a poisoned lock is no reason to stop.
    fn values(&self) -> MutexGuard<'_, Values> {
        self.values.lock().unwrap_or_else(PoisonError::into_inner)
    }
}

/// By topic, the oldest first. The lists are searched from the start, which is
/// fast enough for the about 80 topics of a car.
#[derive(Default)]
struct Values {
    /// At most one value for each topic, also while another one is in flight.
    waiting: VecDeque<(String, Message)>,
    /// At most one value for each topic: MQTT does not say that a broker
    /// retains two values of a topic in the order it received them.
    in_flight: Vec<(String, Message)>,
}

impl Values {
    fn put(&mut self, topic: String, message: Message) {
        match self.waiting.iter_mut().find(|(other, _)| *other == topic) {
            Some((_, waiting)) => *waiting = message,
            None => self.waiting.push_back((topic, message)),
        }
    }

    fn take(&mut self) -> Option<(String, Message)> {
        let position = self
            .waiting
            .iter()
            .position(|(topic, _)| !self.is_in_flight(topic))?;
        let next = self.waiting.remove(position)?;
        self.in_flight.push(next.clone());
        Some(next)
    }

    fn settle(&mut self, topic: &str) {
        self.in_flight.retain(|(other, _)| other != topic);
    }

    fn connection_lost(&mut self) {
        for (topic, message) in std::mem::take(&mut self.in_flight).into_iter().rev() {
            if !self.waiting.iter().any(|(other, _)| *other == topic) {
                self.waiting.push_front((topic, message));
            }
        }
    }

    fn is_in_flight(&self, topic: &str) -> bool {
        self.in_flight.iter().any(|(other, _)| other == topic)
    }
}

#[cfg(test)]
mod tests {
    use super::{Message, Retain, Values};

    fn put(values: &mut Values, topic: &str, value: &str) {
        let message = Message {
            value: value.to_owned(),
            retain: Retain::Retain,
        };
        values.put(topic.to_owned(), message);
    }

    /// Takes everything that can be sent, as `topic=value`.
    fn take_all(values: &mut Values) -> Vec<String> {
        std::iter::from_fn(|| values.take())
            .map(|(topic, message)| format!("{topic}={}", message.value))
            .collect()
    }

    #[test]
    fn sends_every_topic_once_the_oldest_first() {
        let mut values = Values::default();
        put(&mut values, "b", "1");
        put(&mut values, "a", "1");
        assert_eq!(take_all(&mut values), ["b=1", "a=1"]);
        assert_eq!(take_all(&mut values), [""; 0]);
    }

    #[test]
    fn replaces_a_waiting_value_without_changing_its_turn() {
        let mut values = Values::default();
        put(&mut values, "a", "1");
        put(&mut values, "b", "1");
        put(&mut values, "a", "2");
        assert_eq!(take_all(&mut values), ["a=2", "b=1"]);
    }

    #[test]
    fn holds_back_newer_values_until_the_broker_answers() {
        let mut values = Values::default();
        put(&mut values, "a", "1");
        assert_eq!(take_all(&mut values), ["a=1"]);

        put(&mut values, "a", "2");
        put(&mut values, "a", "3");
        put(&mut values, "b", "1");
        assert_eq!(take_all(&mut values), ["b=1"]);

        values.settle("a");
        assert_eq!(take_all(&mut values), ["a=3"]);
    }

    #[test]
    fn forgets_a_value_the_broker_answered_to() {
        let mut values = Values::default();
        put(&mut values, "a", "1");
        assert_eq!(take_all(&mut values), ["a=1"]);

        values.settle("a");
        values.connection_lost();
        assert_eq!(take_all(&mut values), [""; 0]);
    }

    #[test]
    fn sends_unanswered_values_again_in_their_order_before_the_waiting_ones() {
        let mut values = Values::default();
        put(&mut values, "b", "1");
        put(&mut values, "a", "1");
        assert_eq!(take_all(&mut values), ["b=1", "a=1"]);

        put(&mut values, "c", "1");
        values.connection_lost();
        assert_eq!(take_all(&mut values), ["b=1", "a=1", "c=1"]);
    }

    #[test]
    fn sends_only_the_newer_value_after_the_connection_was_lost() {
        let mut values = Values::default();
        put(&mut values, "a", "1");
        assert_eq!(take_all(&mut values), ["a=1"]);

        put(&mut values, "a", "2");
        values.connection_lost();
        assert_eq!(take_all(&mut values), ["a=2"]);
    }
}
