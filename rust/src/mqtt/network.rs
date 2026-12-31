//! Opens the connection to the broker, up to where MQTT starts.
//!
//! rumqttc is not used for this. It tries all addresses of the broker within
//! one time limit, so it never gets to an IPv4 address if an IPv6 address before
//! it does not answer. And it takes no connection that others opened.

use std::{io, net::SocketAddr, sync::Arc, time::Duration};

use tokio::{
    io::{AsyncRead, AsyncWrite},
    net::{TcpStream, lookup_host},
    time::timeout,
};
use tokio_rustls::TlsConnector;

use super::options::Options;

/// How long to wait for each step. The Elixir app connects with the same limit.
pub const LIMIT: Duration = Duration::from_secs(10);

/// A connection with or without TLS.
pub trait Stream: AsyncRead + AsyncWrite + Send + Unpin {}

impl<S: AsyncRead + AsyncWrite + Send + Unpin> Stream for S {}

pub async fn open(options: &Options) -> io::Result<Box<dyn Stream>> {
    // Without a limit: the system has its own, and may ask several servers.
    let addresses = lookup_host((options.host.as_str(), options.port)).await?;
    let addresses = of_family(addresses, options.ipv6);
    if addresses.is_empty() {
        let family = if options.ipv6 { "IPv6" } else { "IPv4" };
        let error = format!("the broker has no {family} address, see MQTT_IPV6");
        return Err(io::Error::new(io::ErrorKind::NotFound, error));
    }

    let stream = first(addresses, LIMIT, TcpStream::connect).await?;
    let Some(tls) = &options.tls else {
        return Ok(Box::new(stream));
    };
    let connector = TlsConnector::from(Arc::clone(&tls.config));
    let stream = within(LIMIT, connector.connect(tls.name.clone(), stream))
        .await
        .map_err(|error| io::Error::new(error.kind(), format!("TLS: {error}")))?;
    Ok(Box::new(stream))
}

fn of_family(addresses: impl Iterator<Item = SocketAddr>, ipv6: bool) -> Vec<SocketAddr> {
    addresses
        .filter(|address| address.is_ipv6() == ipv6)
        .collect()
}

/// Connects to the first address that answers within `limit`.
async fn first<T, C>(
    addresses: Vec<SocketAddr>,
    limit: Duration,
    connect: impl Fn(SocketAddr) -> C + Send,
) -> io::Result<T>
where
    T: Send,
    C: Future<Output = io::Result<T>> + Send,
{
    let mut result = Err(io::ErrorKind::NotFound.into());
    for address in addresses {
        result = within(limit, connect(address)).await;
        if result.is_ok() {
            break;
        }
    }
    result
}

async fn within<T>(
    limit: Duration,
    step: impl Future<Output = io::Result<T>> + Send,
) -> io::Result<T> {
    timeout(limit, step).await.unwrap_or_else(|_| {
        let error = format!("no answer within {limit:?}");
        Err(io::Error::new(io::ErrorKind::TimedOut, error))
    })
}

#[cfg(test)]
mod tests {
    use std::{
        future::pending,
        io,
        net::{Ipv4Addr, Ipv6Addr, SocketAddr},
        time::Duration,
    };

    use super::{first, of_family};

    const LIMIT: Duration = Duration::from_millis(10);

    fn addresses() -> [SocketAddr; 3] {
        [
            (Ipv6Addr::LOCALHOST, 1).into(),
            (Ipv4Addr::LOCALHOST, 1).into(),
            (Ipv4Addr::LOCALHOST, 2).into(),
        ]
    }

    #[test]
    fn uses_only_the_configured_family() {
        let [v6, v4, other] = addresses();
        assert_eq!(of_family([v6, v4, other].into_iter(), false), [v4, other]);
        assert_eq!(of_family([v6, v4, other].into_iter(), true), [v6]);
    }

    #[tokio::test]
    async fn an_address_that_never_answers_does_not_hold_up_the_next_one() {
        let connect = async |address: SocketAddr| match address.port() {
            1 => pending().await,
            port => Ok(port),
        };
        let connected = first(addresses().to_vec(), LIMIT, connect).await;
        assert_eq!(connected.ok(), Some(2));

        let connected = first(addresses()[..2].to_vec(), LIMIT, connect).await;
        assert_eq!(
            connected.map_err(|error| error.kind()),
            Err(io::ErrorKind::TimedOut)
        );
    }

    #[tokio::test]
    async fn an_address_that_refuses_does_not_hold_up_the_next_one() {
        let connect = async |address: SocketAddr| match address.port() {
            1 => Err(io::ErrorKind::ConnectionRefused.into()),
            port => Ok(port),
        };
        let connected = first(addresses().to_vec(), LIMIT, connect).await;
        assert_eq!(connected.ok(), Some(2));
    }
}
