defmodule TeslaMate.Contract.Vault do
  @moduledoc """
  The encryption of the API tokens in the database (`private.tokens`).

  `given`: `encryption_key` is the value of `ENCRYPTION_KEY`; `ciphertext`,
  the stored bytes in Base64, is decrypted. `encrypt` is a plaintext instead,
  which is encrypted, taken apart and decrypted again.

  The result of decrypting is `{"plaintext": ...}`, or `{"error": true}` if
  the key does not fit or the bytes are damaged. The one of encrypting names
  the parts of the stored bytes that are the same every time.

  Without `ENCRYPTION_KEY` (null), the key is read from the file
  `tm_encryption.key`, which an earlier version wrote: `key_files` has its
  content by directory, `tmp` or `import`. `after_restart: true` encrypts,
  starts TeslaMate again and decrypts. A random key, which has 49 to 64
  characters, is `$key` in the log, centered in a line of 80.
  """
  @behaviour TeslaMate.Contract

  import ExUnit.Callbacks, only: [start_supervised!: 1, stop_supervised: 1, on_exit: 1]

  alias TeslaMate.{Contract, Vault}

  @impl true
  def run(given) do
    [key, ciphertext, plaintext, key_files, restart?] =
      Contract.take!(
        given,
        ["encryption_key"],
        ["ciphertext", "encrypt", "key_files", "after_restart"]
      )

    write_key_files(key_files || %{})
    start_vault(key)

    cond do
      restart? -> restart(plaintext)
      plaintext -> encrypt(plaintext)
      true -> ciphertext |> Base.decode64!() |> decrypt()
    end
  end

  @impl true
  def logged(message) do
    Regex.replace(~r/^( +)([\w+\/]{49,64})( +)$/m, message, fn line, before, key, _after ->
      left = String.length(before)
      centered? = String.length(line) == 80 and left == div(80 - String.length(key), 2)
      if centered?, do: "$key", else: line
    end)
  end

  defp restart(plaintext) do
    ciphertext = Vault.encrypt!(plaintext)
    :ok = stop_supervised(Vault)
    start_supervised!(Vault)
    decrypt(ciphertext)
  end

  # Both directories are the case's own, so that no key of this machine counts.
  defp write_key_files(files) do
    tmp_dir = System.get_env("TMPDIR")
    base = Contract.directory()

    on_exit(fn ->
      if tmp_dir, do: System.put_env("TMPDIR", tmp_dir), else: System.delete_env("TMPDIR")
    end)

    for {directory, variable} <- [{"tmp", "TMPDIR"}, {"import", "IMPORT_DIR"}] do
      path = Path.join(base, directory)
      File.mkdir_p!(path)
      if key = files[directory], do: File.write!(Path.join(path, "tm_encryption.key"), key)
      System.put_env(variable, path)
    end
  end

  defp decrypt(ciphertext) do
    case Vault.decrypt(ciphertext) do
      {:ok, plaintext} when is_binary(plaintext) -> %{plaintext: plaintext}
      _error -> %{error: true}
    end
  end

  defp encrypt(plaintext) do
    ciphertext = Vault.encrypt!(plaintext)

    <<1, length, tag::binary-size(length), _iv::binary-size(12), _auth_tag::binary-size(16),
      body::binary>> = ciphertext

    %{
      header: %{type: 1, length: length, tag: tag},
      iv_and_auth_tag_bytes: byte_size(ciphertext) - 2 - length - byte_size(body),
      body_bytes: byte_size(body),
      differs_every_time: ciphertext != Vault.encrypt!(plaintext),
      decrypted: decrypt(ciphertext)
    }
  end

  defp start_vault(key) do
    config = Application.get_env(:teslamate, Vault)
    on_exit(fn -> Application.put_env(:teslamate, Vault, config) end)
    Application.put_env(:teslamate, Vault, Keyword.put(config || [], :key, key))
    start_supervised!(Vault)
  end
end
