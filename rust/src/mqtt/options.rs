//! Translates the configuration into what a connection takes.

use std::sync::Arc;

use bytes::{Bytes, BytesMut};
use rumqttc::v5::mqttbytes::v5::{Connect, ConnectProperties, Login, Packet};
use tokio_rustls::rustls::{
    self, ClientConfig, DigitallySignedStruct, RootCertStore, SignatureScheme,
    client::danger::{HandshakeSignatureValid, ServerCertVerified, ServerCertVerifier},
    crypto::ring,
    pki_types::{CertificateDer, ServerName, UnixTime},
};

use super::{Error, answer, session::KEEP_ALIVE};
use crate::config::{Mqtt as Config, Password};

/// No `Debug`: the request contains the password.
#[derive(Clone)]
pub struct Options {
    pub host: String,
    pub port: u16,
    /// Whether to use the IPv6 addresses of the host instead of the IPv4 ones.
    pub ipv6: bool,
    pub tls: Option<Tls>,
    /// The first packet, which asks for the connection and logs in.
    pub request: Bytes,
}

#[derive(Clone)]
pub struct Tls {
    pub config: Arc<ClientConfig>,
    /// What the certificate has to be for.
    pub name: ServerName<'static>,
}

pub fn from_config(config: Config) -> Result<Options, Error> {
    let tls = if config.tls {
        let name = ServerName::try_from(config.host.clone())
            .map_err(|error| Error::Tls(Box::new(error)))?;
        let config = Arc::new(tls_config(config.tls_accept_invalid_certs)?);
        Some(Tls { config, name })
    } else {
        None
    };
    Ok(Options {
        request: request(
            config.username.as_deref().unwrap_or_default(),
            config.password.as_ref().map_or("", Password::as_str),
        )?,
        host: config.host,
        port: config.port.unwrap_or(if config.tls { 8883 } else { 1883 }),
        ipv6: config.ipv6,
        tls,
    })
}

/// MQTT 5 allows a username without a password and the reverse. rumqttc does not
/// write one that is empty.
fn request(username: &str, password: &str) -> Result<Bytes, Error> {
    let mut properties = ConnectProperties::new();
    properties.max_packet_size = Some(answer::LARGEST);
    let connect = Connect {
        keep_alive: KEEP_ALIVE.as_secs().try_into().unwrap_or(u16::MAX),
        client_id: client_id(),
        clean_start: true,
        properties: Some(properties),
    };

    let mut request = BytesMut::new();
    Packet::Connect(connect, None, Some(Login::new(username, password)))
        .write(&mut request, None)
        .map_err(|error| Error::Request(Box::new(error)))?;
    Ok(request.freeze())
}

/// The prefix of the Elixir app and a random part. A broker closes the
/// connection of a client as soon as another one with the same id connects, so
/// two instances must not share one, not even on the same host.
///
/// 22 bytes long: a broker may refuse more than 23.
fn client_id() -> String {
    format!("TESLAMATE_{:012X}", rand::random::<u64>() >> 16)
}

/// The root certificates are compiled in, as in the Elixir app: a container
/// often has none.
///
/// The crypto provider is named here, as a library cannot rely on the binary
/// to install one for the whole process: without it, rustls panics as soon as
/// a dependency compiles in a second provider.
fn tls_config(accept_invalid_certs: bool) -> Result<ClientConfig, Error> {
    let config = ClientConfig::builder_with_provider(Arc::new(ring::default_provider()))
        .with_safe_default_protocol_versions()
        .map_err(|error| Error::Tls(Box::new(error)))?;

    let config = if accept_invalid_certs {
        config
            .dangerous()
            .with_custom_certificate_verifier(Arc::new(AcceptAnyCertificate))
    } else {
        config.with_root_certificates(RootCertStore {
            roots: webpki_roots::TLS_SERVER_ROOTS.to_vec(),
        })
    };
    Ok(config.with_no_client_auth())
}

/// Encrypts the connection without checking who is at the other end.
///
/// That includes the signature, which only proves that the broker has the key
/// of its certificate. Without a check of the certificate that protects from
/// nothing, but it would refuse certificates that rustls cannot read, such as
/// those of X.509 version 1.
#[derive(Debug)]
struct AcceptAnyCertificate;

impl ServerCertVerifier for AcceptAnyCertificate {
    fn verify_server_cert(
        &self,
        _certificate: &CertificateDer<'_>,
        _intermediates: &[CertificateDer<'_>],
        _server_name: &ServerName<'_>,
        _ocsp_response: &[u8],
        _now: UnixTime,
    ) -> Result<ServerCertVerified, rustls::Error> {
        Ok(ServerCertVerified::assertion())
    }

    fn verify_tls12_signature(
        &self,
        _message: &[u8],
        _certificate: &CertificateDer<'_>,
        _signature: &DigitallySignedStruct,
    ) -> Result<HandshakeSignatureValid, rustls::Error> {
        Ok(HandshakeSignatureValid::assertion())
    }

    fn verify_tls13_signature(
        &self,
        _message: &[u8],
        _certificate: &CertificateDer<'_>,
        _signature: &DigitallySignedStruct,
    ) -> Result<HandshakeSignatureValid, rustls::Error> {
        Ok(HandshakeSignatureValid::assertion())
    }

    /// More than ring can verify, as nothing is verified: a broker whose key
    /// fits none of them ends the handshake.
    fn supported_verify_schemes(&self) -> Vec<SignatureScheme> {
        vec![
            SignatureScheme::ECDSA_NISTP256_SHA256,
            SignatureScheme::ECDSA_NISTP384_SHA384,
            SignatureScheme::ECDSA_NISTP521_SHA512,
            SignatureScheme::ED25519,
            SignatureScheme::ED448,
            SignatureScheme::RSA_PSS_SHA256,
            SignatureScheme::RSA_PSS_SHA384,
            SignatureScheme::RSA_PSS_SHA512,
            SignatureScheme::RSA_PKCS1_SHA256,
            SignatureScheme::RSA_PKCS1_SHA384,
            SignatureScheme::RSA_PKCS1_SHA512,
        ]
    }
}

#[cfg(test)]
mod tests {
    use tokio_rustls::rustls::{
        SignatureScheme, client::danger::ServerCertVerifier, crypto::CryptoProvider,
    };

    use super::{AcceptAnyCertificate, Config, client_id, from_config, ring, tls_config};

    fn config(port: Option<u16>, tls: bool) -> Config {
        Config {
            username: None,
            password: None,
            tls,
            tls_accept_invalid_certs: false,
            host: "broker".to_owned(),
            port,
            ipv6: false,
        }
    }

    #[test]
    fn connects_to_the_port_of_the_protocol_unless_one_is_set() {
        for (port, tls, expected) in [
            (None, false, 1883),
            (None, true, 8883),
            (Some(1884), false, 1884),
            (Some(8884), true, 8884),
        ] {
            let options = from_config(config(port, tls)).ok();
            assert_eq!(
                options.map(|options| (
                    options.host,
                    options.port,
                    options.tls.map(|tls| tls.name.to_str().into_owned())
                )),
                Some((
                    "broker".to_owned(),
                    expected,
                    tls.then(|| "broker".to_owned())
                ))
            );
        }
    }

    #[test]
    fn uses_ipv6_only_if_configured() {
        for ipv6 in [false, true] {
            let options = from_config(Config {
                ipv6,
                ..config(None, false)
            });
            assert!(options.is_ok_and(|options| options.ipv6 == ipv6));
        }
    }

    #[test]
    fn accepting_invalid_certificates_does_not_turn_tls_on() {
        let options = from_config(Config {
            tls_accept_invalid_certs: true,
            ..config(None, false)
        });
        assert!(options.is_ok_and(|options| options.tls.is_none()));
    }

    #[test]
    fn gives_every_instance_a_client_id_of_its_own() {
        let id = client_id();
        let random = id.strip_prefix("TESLAMATE_").unwrap_or_default();
        assert_eq!(random.len(), 12, "{id}");
        assert!(random.chars().all(|c| c.is_ascii_hexdigit()), "{id}");
        assert_ne!(client_id(), id);
    }

    #[test]
    fn accepts_invalid_certificates_of_every_kind_of_key() {
        let schemes = AcceptAnyCertificate.supported_verify_schemes();
        let verifiable = ring::default_provider()
            .signature_verification_algorithms
            .supported_schemes();
        assert!(verifiable.iter().all(|scheme| schemes.contains(scheme)));
        assert!(schemes.contains(&SignatureScheme::ECDSA_NISTP521_SHA512));
        assert!(schemes.contains(&SignatureScheme::ED448));
    }

    #[test]
    fn needs_no_process_wide_crypto_provider() {
        assert!(CryptoProvider::get_default().is_none());
        assert!(tls_config(false).is_ok());
        assert!(tls_config(true).is_ok());
    }
}
