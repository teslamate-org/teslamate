use std::ffi::OsStr;

use clap::{
    Arg, ArgAction, Command, Error,
    builder::{StringValueParser, TypedValueParser, ValueParserFactory},
    error::ErrorKind,
    parser::ValueSource,
};

#[derive(clap::Args)]
pub struct Config {
    #[arg(long, env = "ADD_OPERAND_A", default_value_t = 1)]
    pub operand_a: i32,

    #[arg(long, env = "ADD_OPERAND_B", default_value_t = 2)]
    pub operand_b: i32,
}

/// Connection to the Postgres database, read from the same environment
/// variables as the Elixir app (`elixir/config/runtime.exs`). As there in
/// production, every variable but the port is required.
///
/// Not part of [`Config`] yet: the binary does not use the database, so it
/// must not require these variables.
///
/// No `Debug`: the struct holds the password.
#[derive(clap::Args)]
pub struct Database {
    #[arg(long = "database-user", env = "DATABASE_USER")]
    pub user: String,

    /// Read from the environment only; rejected on the command line
    #[arg(long = "database-pass", env = "DATABASE_PASS")]
    pub pass: Password,

    #[arg(long = "database-host", env = "DATABASE_HOST")]
    pub host: String,

    #[arg(long = "database-port", env = "DATABASE_PORT", default_value_t = 5432)]
    pub port: u16,

    #[arg(long = "database-name", env = "DATABASE_NAME")]
    pub name: String,
}

/// Connection to the MQTT broker, read from the same environment variables as
/// the Elixir app (`elixir/config/runtime.exs`). Only `MQTT_HOST` is required.
///
/// Not part of [`Config`] yet: the binary does not publish anything, so it
/// must not require `MQTT_HOST`.
///
/// The ids are the variables: clap names them in its errors, and they differ
/// from the ids of [`Database`], which one command could not have twice.
///
/// No `Debug`: the struct holds the password.
#[derive(clap::Args)]
pub struct Mqtt {
    #[arg(id = "MQTT_USERNAME", long = "mqtt-username", env = "MQTT_USERNAME")]
    pub username: Option<String>,

    /// Read from the environment only; rejected on the command line
    #[arg(id = "MQTT_PASSWORD", long = "mqtt-password", env = "MQTT_PASSWORD")]
    pub password: Option<Password>,

    #[arg(
        id = "MQTT_TLS",
        long = "mqtt-tls",
        env = "MQTT_TLS",
        action = ArgAction::SetTrue,
        value_parser = switch()
    )]
    pub tls: bool,

    #[arg(
        id = "MQTT_TLS_ACCEPT_INVALID_CERTS",
        long = "mqtt-tls-accept-invalid-certs",
        env = "MQTT_TLS_ACCEPT_INVALID_CERTS",
        action = ArgAction::SetTrue,
        value_parser = switch()
    )]
    pub tls_accept_invalid_certs: bool,

    #[arg(id = "MQTT_HOST", long = "mqtt-host", env = "MQTT_HOST")]
    pub host: String,

    /// 1883 by default, 8883 with TLS
    #[arg(id = "MQTT_PORT", long = "mqtt-port", env = "MQTT_PORT")]
    pub port: Option<u16>,

    /// Use the IPv6 addresses of the broker instead of the IPv4 ones
    #[arg(
        id = "MQTT_IPV6",
        long = "mqtt-ipv6",
        env = "MQTT_IPV6",
        action = ArgAction::SetTrue,
        value_parser = switch()
    )]
    pub ipv6: bool,
}

/// Only `true` turns a switch on, as in the Elixir app. Any other value, an
/// empty one included, leaves it off.
fn switch() -> impl TypedValueParser<Value = bool> {
    StringValueParser::new().map(|value| value == "true")
}

/// A password, accepted from the environment only: on the command line it
/// would show up in the process list. Every setting of this type is checked, as
/// clap takes the parser from the type.
///
/// The setting still has a flag: without one clap makes it positional, and
/// hiding it would drop its variable from `--help`.
///
/// No `Debug`, so that it does not end up in a log.
#[derive(Clone)]
pub struct Password(String);

impl Password {
    #[must_use]
    pub fn as_str(&self) -> &str {
        &self.0
    }
}

impl From<String> for Password {
    fn from(password: String) -> Self {
        Self(password)
    }
}

impl ValueParserFactory for Password {
    type Parser = PasswordParser;

    fn value_parser() -> Self::Parser {
        PasswordParser
    }
}

/// Rejects a [`Password`] from the command line.
#[derive(Clone)]
pub struct PasswordParser;

impl TypedValueParser for PasswordParser {
    type Value = Password;

    /// A value of unknown source is rejected, too.
    fn parse_ref(
        &self,
        command: &Command,
        arg: Option<&Arg>,
        value: &OsStr,
    ) -> Result<Password, Error> {
        self.parse_ref_(command, arg, value, ValueSource::CommandLine)
    }

    fn parse_ref_(
        &self,
        command: &Command,
        arg: Option<&Arg>,
        value: &OsStr,
        source: ValueSource,
    ) -> Result<Password, Error> {
        if source == ValueSource::CommandLine {
            let variable = arg
                .and_then(Arg::get_env)
                .map_or_else(|| "A password".into(), OsStr::to_string_lossy);
            return Err(Error::raw(
                ErrorKind::ValueValidation,
                format!("{variable} must be set in the environment, not on the command line"),
            ));
        }
        StringValueParser::new()
            .parse_ref(command, arg, value)
            .map(Password)
    }
}

#[cfg(test)]
mod tests {
    use clap::{CommandFactory, Parser, error::ErrorKind};

    use super::Config;

    // clap reads the process environment whenever an argument is missing on
    // the command line. So the tests check the declarations and parse with
    // every argument given as a flag, which never consults the environment.
    #[derive(Parser)]
    struct Cli {
        #[command(flatten)]
        config: Config,
    }

    /// The environment variable and default value declared for `id`.
    fn declared(id: &str) -> Option<(String, String)> {
        let command = Cli::command();
        let arg = command.get_arguments().find(|arg| arg.get_id() == id)?;
        Some((
            arg.get_env()?.to_str()?.to_owned(),
            arg.get_default_values().first()?.to_str()?.to_owned(),
        ))
    }

    #[test]
    fn declares_the_environment_variables_and_defaults() {
        assert_eq!(
            declared("operand_a"),
            Some(("ADD_OPERAND_A".to_owned(), "1".to_owned()))
        );
        assert_eq!(
            declared("operand_b"),
            Some(("ADD_OPERAND_B".to_owned(), "2".to_owned()))
        );
    }

    #[test]
    fn parses_operands_as_integers() {
        let parse = |value: &str| {
            Cli::try_parse_from(["test", "--operand-a", value, "--operand-b", "0"])
                .map(|cli| cli.config.operand_a)
        };
        assert_eq!(parse("5").ok(), Some(5));
        assert_eq!(
            parse("abc").map_err(|error| error.kind()).err(),
            Some(ErrorKind::ValueValidation)
        );
    }
}

#[cfg(test)]
mod database_tests {
    use clap::{ArgMatches, Command, CommandFactory, FromArgMatches, Parser, error::ErrorKind};

    use super::Database;

    // As in `tests` above, parsing never depends on the environment: every
    // argument but the password is given as a flag, and the password, which
    // must come from the environment, is read from the variable `env` instead
    // of `DATABASE_PASS` (or from none), so the tests set no variable.
    #[derive(Parser)]
    struct Cli {
        #[command(flatten)]
        database: Database,
    }

    fn command(env: Option<&'static str>) -> Command {
        Cli::command().mut_arg("pass", |arg| arg.env(env))
    }

    fn parse(
        env: Option<&'static str>,
        port: &str,
        extra: &[&str],
    ) -> Result<Database, clap::Error> {
        let args = [
            "test",
            "--database-user",
            "user",
            "--database-host",
            "host",
            "--database-port",
            port,
            "--database-name",
            "name",
        ];
        let matches: ArgMatches = command(env).try_get_matches_from(args.iter().chain(extra))?;
        Cli::from_arg_matches(&matches).map(|cli| cli.database)
    }

    /// The environment variable declared for `id` and whether it is required.
    fn declared(id: &str) -> Option<(String, bool)> {
        let command = Cli::command();
        let arg = command.get_arguments().find(|arg| arg.get_id() == id)?;
        Some((arg.get_env()?.to_str()?.to_owned(), arg.is_required_set()))
    }

    #[test]
    fn requires_every_variable_but_the_port() {
        for (id, env) in [
            ("user", "DATABASE_USER"),
            ("pass", "DATABASE_PASS"),
            ("host", "DATABASE_HOST"),
            ("name", "DATABASE_NAME"),
        ] {
            assert_eq!(declared(id), Some((env.to_owned(), true)), "{id}");
        }
        assert_eq!(declared("port"), Some(("DATABASE_PORT".to_owned(), false)));
    }

    #[test]
    fn defaults_the_port_to_5432() {
        let command = Cli::command();
        let default = command
            .get_arguments()
            .find(|arg| arg.get_id() == "port")
            .and_then(|arg| arg.get_default_values().first()?.to_str());
        assert_eq!(default, Some("5432"));
    }

    #[test]
    fn parses_the_settings() {
        // PATH stands in for DATABASE_PASS: every test process has it.
        let path = std::env::var("PATH").ok();
        assert_eq!(
            parse(Some("PATH"), "7000", &[]).ok().map(|d| (
                d.user,
                d.pass.as_str().to_owned(),
                d.host,
                d.port,
                d.name
            )),
            path.map(|path| (
                "user".to_owned(),
                path,
                "host".to_owned(),
                7000,
                "name".to_owned()
            ))
        );
    }

    #[test]
    fn rejects_the_password_on_the_command_line() {
        let secret = ["--database-pass", "secret"];
        let error = parse(Some("DATABASE_PASS"), "7000", &secret).err();
        assert_eq!(
            error.map(|error| (error.kind(), error.to_string())),
            Some((
                ErrorKind::ValueValidation,
                "error: DATABASE_PASS must be set in the environment, not on the command line"
                    .to_owned()
            ))
        );
    }

    #[test]
    fn requires_the_password() {
        assert_eq!(
            parse(None, "7000", &[]).map_err(|error| error.kind()).err(),
            Some(ErrorKind::MissingRequiredArgument)
        );
    }

    #[test]
    fn parses_the_port_as_a_port_number() {
        assert_eq!(
            parse(Some("PATH"), "65536", &[])
                .map_err(|error| error.kind())
                .err(),
            Some(ErrorKind::ValueValidation)
        );
    }
}

#[cfg(test)]
mod mqtt_tests {
    use clap::{
        ArgMatches, Command, CommandFactory, FromArgMatches, Parser, builder::TypedValueParser,
        error::ErrorKind,
    };

    use super::{Database, Mqtt, switch};

    #[derive(Parser)]
    struct Cli {
        #[command(flatten)]
        mqtt: Mqtt,
    }

    /// The command without its variables, as in `database_tests`: `id` is read
    /// from the variable `env` instead, every other setting only from `args`.
    fn parse(id: &str, env: Option<&'static str>, args: &[&str]) -> Result<Mqtt, clap::Error> {
        let command = Cli::command()
            .mut_args(|arg| arg.env(None::<&str>))
            .mut_arg(id, |arg| arg.env(env));
        let args = ["test", "--mqtt-host", "broker"].iter().chain(args);
        let matches: ArgMatches = command.try_get_matches_from(args)?;
        Cli::from_arg_matches(&matches).map(|cli| cli.mqtt)
    }

    #[test]
    fn reads_the_variables_of_the_elixir_app_and_requires_only_the_host() {
        let command = Cli::command();
        let mut declared: Vec<(&str, bool)> = command
            .get_arguments()
            .filter_map(|arg| Some((arg.get_env()?.to_str()?, arg.is_required_set())))
            .collect();
        declared.sort_unstable();
        assert_eq!(
            declared,
            [
                ("MQTT_HOST", true),
                ("MQTT_IPV6", false),
                ("MQTT_PASSWORD", false),
                ("MQTT_PORT", false),
                ("MQTT_TLS", false),
                ("MQTT_TLS_ACCEPT_INVALID_CERTS", false),
                ("MQTT_USERNAME", false),
            ]
        );
    }

    #[test]
    fn has_the_defaults_of_the_elixir_app() -> Result<(), clap::Error> {
        let mqtt = parse("MQTT_PORT", None, &[])?;
        assert_eq!(mqtt.host, "broker");
        assert_eq!(mqtt.port, None);
        assert_eq!(mqtt.username, None);
        assert!(mqtt.password.is_none());
        assert!(!mqtt.tls);
        assert!(!mqtt.tls_accept_invalid_certs);
        assert!(!mqtt.ipv6);
        Ok(())
    }

    #[test]
    fn parses_the_settings() -> Result<(), clap::Error> {
        let args = [
            "--mqtt-port",
            "8884",
            "--mqtt-username",
            "user",
            "--mqtt-tls",
            "--mqtt-tls-accept-invalid-certs",
            "--mqtt-ipv6",
        ];
        // PATH stands in for MQTT_PASSWORD: every test process has it.
        let mqtt = parse("MQTT_PASSWORD", Some("PATH"), &args)?;
        assert_eq!(mqtt.port, Some(8884));
        assert_eq!(mqtt.username.as_deref(), Some("user"));
        assert_eq!(
            mqtt.password.map(|password| password.as_str().to_owned()),
            std::env::var("PATH").ok()
        );
        assert!(mqtt.tls);
        assert!(mqtt.tls_accept_invalid_certs);
        assert!(mqtt.ipv6);
        Ok(())
    }

    #[test]
    fn turns_a_switch_on_only_if_it_is_true() -> Result<(), clap::Error> {
        let parse_switch =
            |value: &str| switch().parse_ref(&Command::new("test"), None, value.as_ref());
        assert!(parse_switch("true")?);
        for value in ["", "false", "1", "yes", "on", "TRUE", " true"] {
            assert!(!parse_switch(value)?, "{value:?}");
        }

        // PATH is set, but not to `true`.
        assert!(!parse("MQTT_TLS", Some("PATH"), &[])?.tls);
        let id = "MQTT_TLS_ACCEPT_INVALID_CERTS";
        assert!(!parse(id, Some("PATH"), &[])?.tls_accept_invalid_certs);
        assert!(!parse("MQTT_IPV6", Some("PATH"), &[])?.ipv6);
        Ok(())
    }

    #[test]
    fn rejects_the_password_on_the_command_line() {
        let secret = ["--mqtt-password", "secret"];
        let error = parse("MQTT_PASSWORD", Some("MQTT_PASSWORD"), &secret).err();
        assert_eq!(
            error.map(|error| (error.kind(), error.to_string())),
            Some((
                ErrorKind::ValueValidation,
                "error: MQTT_PASSWORD must be set in the environment, not on the command line"
                    .to_owned()
            ))
        );
    }

    #[test]
    fn names_the_variable_that_is_missing() {
        let command = Cli::command().mut_args(|arg| arg.env(None::<&str>));
        let error = command.try_get_matches_from(["test"]).err();
        assert!(error.is_some_and(|error| {
            error.kind() == ErrorKind::MissingRequiredArgument
                && error.to_string().contains("MQTT_HOST")
        }));
    }

    #[test]
    fn can_be_combined_with_the_settings_of_the_database() {
        #[derive(Parser)]
        struct Both {
            #[command(flatten)]
            _database: Database,
            #[command(flatten)]
            _mqtt: Mqtt,
        }
        Both::command().debug_assert();
    }
}
