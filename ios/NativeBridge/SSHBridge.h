#ifndef NODEDECK_SSH_BRIDGE_H
#define NODEDECK_SSH_BRIDGE_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/// Generates an Ed25519 SSH keypair:
/// - `priv_path`: PEM PKCS#8 private key (readable by libssh2 + OpenSSL)
/// - `pub_path`: OpenSSH `ssh-ed25519 <base64> <comment>` authorized_keys line
/// Returns 0 on success, negative on error.
int32_t nd_ssh_keygen_ed25519(const char *priv_path, const char *pub_path, const char *comment);

/// Fast non-blocking TCP connect probe to host:port.
/// Returns connect latency in milliseconds (>= 1) on success, or negative on failure/timeout.
int32_t nd_ssh_tcp_probe(const char *host, int32_t port, int32_t timeout_ms);

/// Executes a remote command via SSH2 (libssh2).
int32_t nd_ssh_exec(
    const char *host,
    int32_t port,
    const char *username,
    const char *password,
    const char *priv_key_path,
    const char *pub_key_path,
    const char *command,
    int32_t timeout_sec,
    int32_t *out_exit_code,
    char **out_stdout,
    char **out_stderr
);

/// Executes a remote command with optional stdin payload and private key passphrase.
int32_t nd_ssh_exec_stdin(
    const char *host,
    int32_t port,
    const char *username,
    const char *password,
    const char *priv_key_path,
    const char *pub_key_path,
    const char *key_passphrase,
    const char *command,
    const char *stdin_data,
    int32_t stdin_len,
    int32_t timeout_sec,
    int32_t *out_exit_code,
    char **out_stdout,
    char **out_stderr
);

// MARK: - Interactive PTY Shell

typedef void *NDSshShellHandle;

NDSshShellHandle nd_ssh_shell_open(
    const char *host,
    int32_t port,
    const char *username,
    const char *password,
    const char *priv_key_path,
    const char *pub_key_path,
    const char *key_passphrase,
    int32_t cols,
    int32_t rows,
    char **out_error
);

/// Reads available PTY output bytes. Returns >0 bytes read, 0 on timeout/no data, -1 on EOF/error.
int32_t nd_ssh_shell_read(NDSshShellHandle handle, uint8_t *buf, int32_t buf_len, int32_t timeout_ms);

/// Writes input bytes to PTY. Returns bytes written or negative on error.
int32_t nd_ssh_shell_write(NDSshShellHandle handle, const uint8_t *data, int32_t len);

/// Resizes remote PTY window.
int32_t nd_ssh_shell_resize(NDSshShellHandle handle, int32_t cols, int32_t rows);

/// Closes and frees PTY shell handle.
void nd_ssh_shell_close(NDSshShellHandle handle);

// MARK: - Local TCP Port Forwarding (-L 127.0.0.1:local_port:remote_host:remote_port)

typedef void *NDSshForwardHandle;

NDSshForwardHandle nd_ssh_forward_start(
    const char *ssh_host,
    int32_t ssh_port,
    const char *username,
    const char *password,
    const char *priv_key_path,
    const char *pub_key_path,
    const char *key_passphrase,
    int32_t local_port,
    const char *remote_host,
    int32_t remote_port,
    char **out_error
);

int32_t nd_ssh_forward_is_running(NDSshForwardHandle handle);
void nd_ssh_forward_stop(NDSshForwardHandle handle);

// MARK: - SFTP File Browser Operations

/// Lists a remote directory via SFTP and writes a JSON array string to `*out_json`.
/// Also resolves `""` or `"~"` to the user's home directory and writes the resolved path in the JSON object
/// `{ "path": "...", "entries": [ { "name": "...", "is_dir": true, "size": 123, "mtime": 1700000000, "perms": 493 } ] }`.
int32_t nd_ssh_sftp_list(
    const char *host,
    int32_t port,
    const char *username,
    const char *password,
    const char *priv_key_path,
    const char *pub_key_path,
    const char *key_passphrase,
    const char *remote_path,
    char **out_json,
    char **out_error
);

int32_t nd_ssh_sftp_download(
    const char *host,
    int32_t port,
    const char *username,
    const char *password,
    const char *priv_key_path,
    const char *pub_key_path,
    const char *key_passphrase,
    const char *remote_path,
    const char *local_path,
    char **out_error
);

int32_t nd_ssh_sftp_upload(
    const char *host,
    int32_t port,
    const char *username,
    const char *password,
    const char *priv_key_path,
    const char *pub_key_path,
    const char *key_passphrase,
    const char *local_path,
    const char *remote_path,
    char **out_error
);

int32_t nd_ssh_sftp_mkdir(
    const char *host,
    int32_t port,
    const char *username,
    const char *password,
    const char *priv_key_path,
    const char *pub_key_path,
    const char *key_passphrase,
    const char *remote_path,
    char **out_error
);

int32_t nd_ssh_sftp_delete(
    const char *host,
    int32_t port,
    const char *username,
    const char *password,
    const char *priv_key_path,
    const char *pub_key_path,
    const char *key_passphrase,
    const char *remote_path,
    int32_t is_dir,
    char **out_error
);

void nd_ssh_free(char *ptr);

#ifdef __cplusplus
}
#endif

#endif /* NODEDECK_SSH_BRIDGE_H */
