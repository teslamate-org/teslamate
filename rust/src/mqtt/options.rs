//! Translates the configuration into the options of rumqttc.

use std::{sync::Arc, time::Duration};

use rumqttc::{
    Transport,
    tokio_rustls::rustls::{ClientConfig, RootCertStore, crypto::ring},
    v5::MqttOptions,
};
use tracing::error;

use super::Error;
use crate::config::Mqtt as Config;

pub fn from_config(config: Config) -> Result<MqttOptions, Error> {
    let hostname = gethostname::gethostname();
    let hostname = hostname.to_str().unwrap_or("unknown");
    let client_id = format!("teslamate-{hostname}");

    let mut mqtt_options = MqttOptions::new(client_id, config.host, config.port);
    mqtt_options.set_keep_alive(Duration::from_secs(30));

    if config.tls {
        mqtt_options.set_transport(Transport::tls_with_config(tls_config()?.into()));
    }

    if config.tls_accept_invalid_certs {
        // insert magic here.
    }

    if let (Some(username), Some(password)) = (config.username, config.password) {
        mqtt_options.set_credentials(username, password);
    }
    mqtt_options.set_max_packet_size(Some(100 * 10 * 1024));

    Ok(mqtt_options)
}

/// The crypto provider is named here, as a library cannot rely on the binary
/// to install one for the whole process: without it, rustls panics as soon as
/// a dependency compiles in a second provider.
fn tls_config() -> Result<ClientConfig, Error> {
    let config = ClientConfig::builder_with_provider(Arc::new(ring::default_provider()))
        .with_safe_default_protocol_versions()
        .map_err(|error| Error::Tls(Box::new(error)))?
        .with_root_certificates(get_root_store())
        .with_no_client_auth();
    Ok(config)
}

fn get_root_store() -> RootCertStore {
    let mut root_store = RootCertStore::empty();

    let result = rustls_native_certs::load_native_certs();
    if !result.errors.is_empty() {
        error!("Failed to load native certs: {:?}", result.errors);
        return root_store;
    }

    // Add all certificates to the root store.
    for cert in result.certs {
        _ = root_store.add(cert).map_err(|err| {
            error!("Failed to add certificate: {:?}", err);
        });
    }

    root_store
}

#[cfg(test)]
mod tests {
    use rumqttc::tokio_rustls::rustls::crypto::CryptoProvider;

    use super::tls_config;

    #[test]
    fn needs_no_process_wide_crypto_provider() {
        assert!(CryptoProvider::get_default().is_none());
        assert!(tls_config().is_ok());
    }
}
