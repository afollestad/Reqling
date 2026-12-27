# TLS and client certificates

A project's **Project Settings** hold its client certificates and extra CA certificates.

## Client certificates (mutual TLS)

- **Formats.** A PKCS#12 file (`.p12`/`.pfx`), a PEM certificate and private key (`.crt`/`.key`, RSA or EC, encrypted or not), or an identity already in your Keychain.
- **Matched by host**, such as `api.example.com`, `*.internal`, `host:8443`, or `[::1]:8443`.
- **Passphrases** are stored in your Keychain. Certificates and keys are read in memory and never added to it. Passphrases and Keychain identities stay on each Mac, so with [iCloud sync](projects.md#syncing-with-icloud) you choose them again on another.
- **What you choose on this Mac is used only for the project and host you chose it for:** a Keychain identity, or a file outside the project's folder and repository. If the host pattern changes outside Project Settings, such as from another Mac or a repository, choose the identity or add the certificate again.

## CA certificates

- **Extra CAs** are trusted in addition to the system's.

## Known limitation

- **Explicit EC curves.** macOS can't open a certificate whose EC key uses explicit curve parameters instead of a named curve; Reqling reports this instead of crashing.
- **Fix.** Reissue the certificate from a named-curve key. Re-exporting the same certificate doesn't help.
