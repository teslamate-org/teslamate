//! What still has to reach the broker. These are the delivery rules, without
//! network or clock.
//!
//! Every topic holds a state, so only its newest value counts, and besides it
//! the newest one the broker is to retain. The outbox therefore grows with the
//! number of topics, not with the number of values, and needs no limit.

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

impl Message {
    /// Whether an older value of the same topic is not needed any more. A value
    /// that is not retained does not change what the broker retains, so a
    /// retained one still has to get there.
    fn supersedes(&self, older: &Self) -> bool {
        self.retain == Retain::Retain || older.retain == Retain::NoRetain
    }
}

/// Shared by the publishers, which put values in, and the connection, which
/// takes them out. It outlives every connection.
#[derive(Default)]
pub struct Outbox {
    values: Mutex<Values>,
    changed: Notify,
}

impl Outbox {
    /// Replaces what is still waiting of the topic and superseded. Never waits
    /// for the broker.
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
    /// At most two values for each topic, also while another one is in flight:
    /// a retained one and then one that is not retained.
    waiting: VecDeque<(String, Message)>,
    /// At most one value for each topic: MQTT does not say that a broker
    /// retains two values of a topic in the order it received them.
    in_flight: Vec<(String, Message)>,
}

impl Values {
    /// Takes over the turn of what it supersedes.
    fn put(&mut self, topic: String, message: Message) {
        let superseded =
            |(other, older): &(String, Message)| *other == topic && message.supersedes(older);
        let turn = self.waiting.iter().position(superseded);
        self.waiting.retain(|value| !superseded(value));
        let turn = turn.unwrap_or(self.waiting.len());
        self.waiting.insert(turn, (topic, message));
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
        let unanswered = std::mem::take(&mut self.in_flight);
        let oldest = unanswered.first().map(|(topic, _)| topic.clone());

        for (topic, message) in unanswered.into_iter().rev() {
            let superseded = self
                .waiting
                .iter()
                .any(|(other, newer)| *other == topic && newer.supersedes(&message));
            if !superseded {
                self.waiting.push_front((topic, message));
            }
        }

        // Brokers usually answer in turn, so the oldest value may be the one the
        // connection was closed for. Sent first again, it would hold up all
        // others for as long as the broker does so.
        if let Some(oldest) = oldest {
            let (last, first): (VecDeque<_>, VecDeque<_>) = std::mem::take(&mut self.waiting)
                .into_iter()
                .partition(|(topic, _)| *topic == oldest);
            self.waiting = first;
            self.waiting.extend(last);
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
        put_as(values, topic, value, Retain::Retain);
    }

    fn put_as(values: &mut Values, topic: &str, value: &str, retain: Retain) {
        let value = value.to_owned();
        values.put(topic.to_owned(), Message { value, retain });
    }

    /// Takes and settles one value after the other, as `topic=value`.
    fn deliver_all(values: &mut Values) -> Vec<String> {
        std::iter::from_fn(|| {
            let (topic, message) = values.take()?;
            values.settle(&topic);
            Some(format!("{topic}={}", message.value))
        })
        .collect()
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
    fn sends_unanswered_values_again_before_the_waiting_ones_and_the_oldest_last() {
        let mut values = Values::default();
        put(&mut values, "c", "1");
        put(&mut values, "b", "1");
        put(&mut values, "a", "1");
        assert_eq!(take_all(&mut values), ["c=1", "b=1", "a=1"]);

        put(&mut values, "d", "1");
        values.connection_lost();
        assert_eq!(take_all(&mut values), ["b=1", "a=1", "d=1", "c=1"]);
    }

    #[test]
    fn a_value_that_ends_every_connection_holds_up_no_other() {
        let mut values = Values::default();
        put(&mut values, "bad", "1");
        put(&mut values, "a", "1");
        assert_eq!(take_all(&mut values), ["bad=1", "a=1"]);
        put(&mut values, "bad", "2");
        put(&mut values, "b", "1");
        values.connection_lost();

        assert_eq!(take_all(&mut values), ["a=1", "b=1", "bad=2"]);
        values.settle("a");
        values.settle("b");
        put(&mut values, "a", "2");
        values.connection_lost();
        assert_eq!(take_all(&mut values), ["a=2", "bad=2"]);
    }

    #[test]
    fn delivers_a_retained_value_before_a_newer_one_that_is_not_retained() {
        let mut values = Values::default();
        put(&mut values, "a", "retained 1");
        put_as(&mut values, "a", "1", Retain::NoRetain);
        put(&mut values, "b", "1");
        put_as(&mut values, "a", "2", Retain::NoRetain);
        assert_eq!(take_all(&mut values), ["a=retained 1", "b=1"]);

        values.connection_lost();
        assert_eq!(deliver_all(&mut values), ["b=1", "a=retained 1", "a=2"]);
    }

    #[test]
    fn a_newer_retained_value_replaces_all_others() {
        let mut values = Values::default();
        put(&mut values, "a", "retained 1");
        put_as(&mut values, "a", "1", Retain::NoRetain);
        put(&mut values, "b", "1");
        put(&mut values, "a", "retained 2");
        assert_eq!(deliver_all(&mut values), ["a=retained 2", "b=1"]);

        put_as(&mut values, "a", "2", Retain::NoRetain);
        assert_eq!(take_all(&mut values), ["a=2"]);
        put_as(&mut values, "a", "3", Retain::NoRetain);
        values.connection_lost();
        assert_eq!(take_all(&mut values), ["a=3"]);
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
