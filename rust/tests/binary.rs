//! Runs the binary as a user does: its arguments and environment in, its
//! output and exit code out.

use std::{
    io::Result,
    process::{Command, Output},
};

/// Runs the binary with only the given variables of its own set.
fn run(args: &[&str], env: &[(&str, &str)]) -> Result<Output> {
    Command::new(env!("CARGO_BIN_EXE_teslamate-rust"))
        .args(args)
        .env_clear()
        .envs(env.iter().copied())
        .output()
}

#[test]
fn reports_the_version_of_the_version_file() -> Result<()> {
    let output = run(&["--version"], &[])?;
    let version = include_str!("../../VERSION").trim();
    assert!(output.status.success());
    assert_eq!(
        String::from_utf8_lossy(&output.stdout),
        format!("teslamate-rust {version}\n")
    );
    Ok(())
}

#[test]
fn takes_its_settings_from_the_environment() -> Result<()> {
    let output = run(&[], &[("ADD_OPERAND_A", "20"), ("ADD_OPERAND_B", "22")])?;
    let stdout = String::from_utf8_lossy(&output.stdout);
    assert!(output.status.success());
    assert_eq!(stdout.lines().last(), Some("add(20, 22) = 42"));
    Ok(())
}

#[test]
fn refuses_a_setting_it_cannot_read_and_names_it() -> Result<()> {
    let output = run(&[], &[("ADD_OPERAND_A", "abc")])?;
    assert_eq!(output.status.code(), Some(2));
    assert_eq!(output.stdout, b"");
    assert!(String::from_utf8_lossy(&output.stderr).contains("--operand-a"));
    Ok(())
}

#[test]
fn fails_with_an_exit_code_if_it_has_no_result() -> Result<()> {
    let output = run(&[], &[("ADD_OPERAND_A", "2147483647")])?;
    assert_eq!(output.status.code(), Some(1));
    assert!(String::from_utf8_lossy(&output.stderr).contains("overflows"));
    Ok(())
}
