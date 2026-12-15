#include "SSHBridge.h"

#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <netdb.h>
#include <poll.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <unistd.h>

#include <libssh2.h>
#include <libssh2_sftp.h>
#include <openssl/evp.h>
#include <openssl/pem.h>

static pthread_once_t g_libssh2_once = PTHREAD_ONCE_INIT;

static void init_libssh2_global(void) {
    libssh2_init(0);
}

static uint64_t now_ms(void) {
    struct timeval tv;
    gettimeofday(&tv, NULL);
    return (uint64_t)tv.tv_sec * 1000ULL + (uint64_t)(tv.tv_usec / 1000);
}

static char *dup_str(const char *s) {
    if (!s) return NULL;
    size_t n = strlen(s);
    char *p = (char *)malloc(n + 1);
    if (p) {
        memcpy(p, s, n + 1);
    }
    return p;
}

void nd_ssh_free(char *ptr) {
    if (ptr) free(ptr);
}

static void set_nosigpipe(int fd) {
#ifdef SO_NOSIGPIPE
    int one = 1;
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
#else
    (void)fd;
#endif
}

// MARK: - Ed25519 Key Generation

static void append_u32_be(uint8_t *buf, size_t *pos, uint32_t val) {
    buf[(*pos)++] = (uint8_t)((val >> 24) & 0xFF);
    buf[(*pos)++] = (uint8_t)((val >> 16) & 0xFF);
    buf[(*pos)++] = (uint8_t)((val >> 8) & 0xFF);
    buf[(*pos)++] = (uint8_t)(val & 0xFF);
}

int32_t nd_ssh_keygen_ed25519(const char *priv_path, const char *pub_path, const char *comment) {
    if (!priv_path || !pub_path) return -1;

    EVP_PKEY *pkey = EVP_PKEY_Q_keygen(NULL, NULL, "ED25519");
    if (!pkey) return -2;

    FILE *priv_fp = fopen(priv_path, "wb");
    if (!priv_fp) {
        EVP_PKEY_free(pkey);
        return -3;
    }
    int ok_priv = PEM_write_PrivateKey(priv_fp, pkey, NULL, NULL, 0, NULL, NULL);
    fclose(priv_fp);
    if (!ok_priv) {
        EVP_PKEY_free(pkey);
        return -4;
    }

    uint8_t raw_pub[64];
    size_t raw_pub_len = sizeof(raw_pub);
    if (EVP_PKEY_get_raw_public_key(pkey, raw_pub, &raw_pub_len) != 1 || raw_pub_len != 32) {
        EVP_PKEY_free(pkey);
        return -5;
    }
    EVP_PKEY_free(pkey);

    const char *key_type = "ssh-ed25519";
    uint8_t blob[128];
    size_t pos = 0;
    append_u32_be(blob, &pos, 11);
    memcpy(blob + pos, key_type, 11);
    pos += 11;
    append_u32_be(blob, &pos, (uint32_t)raw_pub_len);
    memcpy(blob + pos, raw_pub, raw_pub_len);
    pos += raw_pub_len;

    char b64[256];
    int b64_len = EVP_EncodeBlock((unsigned char *)b64, blob, (int)pos);
    if (b64_len <= 0) return -6;
    b64[b64_len] = '\0';

    FILE *pub_fp = fopen(pub_path, "wb");
    if (!pub_fp) return -7;
    if (comment && comment[0] != '\0') {
        fprintf(pub_fp, "ssh-ed25519 %s %s\n", b64, comment);
    } else {
        fprintf(pub_fp, "ssh-ed25519 %s\n", b64);
    }
    fclose(pub_fp);
    return 0;
}

// MARK: - Non-blocking TCP Connect with Timeout

static int connect_with_timeout(const char *host, int32_t port, int32_t timeout_ms) {
    char port_str[16];
    snprintf(port_str, sizeof(port_str), "%d", port);

    struct addrinfo hints;
    memset(&hints, 0, sizeof(hints));
    hints.ai_family = AF_UNSPEC;
    hints.ai_socktype = SOCK_STREAM;

    struct addrinfo *res = NULL;
    if (getaddrinfo(host, port_str, &hints, &res) != 0 || !res) {
        return -1;
    }

    int sock = -1;
    for (struct addrinfo *rp = res; rp != NULL; rp = rp->ai_next) {
        int s = socket(rp->ai_family, rp->ai_socktype, rp->ai_protocol);
        if (s < 0) continue;
        set_nosigpipe(s);

        int flags = fcntl(s, F_GETFL, 0);
        if (flags >= 0) {
            fcntl(s, F_SETFL, flags | O_NONBLOCK);
        }

        int rc = connect(s, rp->ai_addr, rp->ai_addrlen);
        if (rc == 0) {
            if (flags >= 0) fcntl(s, F_SETFL, flags);
            sock = s;
            break;
        }
        if (errno == EINPROGRESS) {
            struct pollfd pfd;
            pfd.fd = s;
            pfd.events = POLLOUT;
            int prc = poll(&pfd, 1, timeout_ms);
            if (prc > 0) {
                int so_err = 0;
                socklen_t len = sizeof(so_err);
                if (getsockopt(s, SOL_SOCKET, SO_ERROR, &so_err, &len) == 0 && so_err == 0) {
                    if (flags >= 0) fcntl(s, F_SETFL, flags);
                    sock = s;
                    break;
                }
            }
        }
        close(s);
    }

    freeaddrinfo(res);
    return sock;
}

int32_t nd_ssh_tcp_probe(const char *host, int32_t port, int32_t timeout_ms) {
    if (!host || host[0] == '\0' || port <= 0) return -1;
    int32_t budget = timeout_ms > 0 ? timeout_ms : 3000;
    uint64_t t0 = now_ms();
    int sock = connect_with_timeout(host, port, budget);
    if (sock < 0) return -2;

    // Crucial for EasyTier No-TUN port_forward (`127.0.0.1:360xx`):
    // The local forwarder ALWAYS accepts TCP connect() in ~1ms even when the remote host is
    // powered off or does not run sshd! Verify a real remote "SSH-" protocol banner before
    // reporting SSH reachable so offline hosts & Windows hosts without OpenSSH never false-positive.
    char banner[16];
    size_t got = 0;
    int ok = 0;
    while (got < 4) {
        uint64_t elapsed = now_ms() - t0;
        if ((int64_t)elapsed >= (int64_t)budget) break;
        int remain = (int)((int64_t)budget - (int64_t)elapsed);
        struct pollfd pfd;
        pfd.fd = sock;
        pfd.events = POLLIN;
        pfd.revents = 0;
        int prc = poll(&pfd, 1, remain);
        if (prc <= 0) break;
        ssize_t n = recv(sock, banner + got, sizeof(banner) - got, 0);
        if (n <= 0) break;
        got += (size_t)n;
        if (got >= 4) {
            ok = (memcmp(banner, "SSH-", 4) == 0);
            break;
        }
    }
    close(sock);
    if (!ok) return -3;
    int64_t dt = (int64_t)(now_ms() - t0);
    return dt < 1 ? 1 : (int32_t)dt;
}

// MARK: - Dynamic Buffer Helper

typedef struct {
    char *data;
    size_t len;
    size_t cap;
} DynBuf;

static void dynbuf_append(DynBuf *b, const char *src, size_t n) {
    if (n == 0) return;
    if (b->len + n + 1 > b->cap) {
        size_t new_cap = b->cap ? b->cap * 2 : 4096;
        while (new_cap < b->len + n + 1) new_cap *= 2;
        if (new_cap > 4 * 1024 * 1024) return;
        char *next = (char *)realloc(b->data, new_cap);
        if (!next) return;
        b->data = next;
        b->cap = new_cap;
    }
    memcpy(b->data + b->len, src, n);
    b->len += n;
    b->data[b->len] = '\0';
}

static void dynbuf_append_str(DynBuf *b, const char *s) {
    if (s) dynbuf_append(b, s, strlen(s));
}

static void dynbuf_append_json_escaped(DynBuf *b, const char *s) {
    dynbuf_append(b, "\"", 1);
    if (s) {
        for (const unsigned char *p = (const unsigned char *)s; *p; p++) {
            unsigned char c = *p;
            if (c == '"') dynbuf_append(b, "\\\"", 2);
            else if (c == '\\') dynbuf_append(b, "\\\\", 2);
            else if (c == '\b') dynbuf_append(b, "\\b", 2);
            else if (c == '\f') dynbuf_append(b, "\\f", 2);
            else if (c == '\n') dynbuf_append(b, "\\n", 2);
            else if (c == '\r') dynbuf_append(b, "\\r", 2);
            else if (c == '\t') dynbuf_append(b, "\\t", 2);
            else if (c < 0x20) {
                char esc[8];
                snprintf(esc, sizeof(esc), "\\u%04x", c);
                dynbuf_append_str(b, esc);
            } else {
                dynbuf_append(b, (const char *)p, 1);
            }
        }
    }
    dynbuf_append(b, "\"", 1);
}

// MARK: - Shared SSH Session Connect & Authentication

static void kbd_interactive_cb(
    const char *name, int name_len,
    const char *instruction, int instruction_len,
    int num_prompts,
    const LIBSSH2_USERAUTH_KBDINT_PROMPT *prompts,
    LIBSSH2_USERAUTH_KBDINT_RESPONSE *responses,
    void **abstract
) {
    (void)name; (void)name_len; (void)instruction; (void)instruction_len; (void)prompts;
    const char *pwd = (abstract && *abstract) ? (const char *)(*abstract) : "";
    for (int i = 0; i < num_prompts; i++) {
        responses[i].text = dup_str(pwd);
        responses[i].length = (unsigned int)strlen(pwd);
    }
}

static char *read_file_all(const char *path, size_t *out_len) {
    if (!path || path[0] == '\0') return NULL;
    FILE *fp = fopen(path, "rb");
    if (!fp) return NULL;
    fseek(fp, 0, SEEK_END);
    long sz = ftell(fp);
    if (sz <= 0 || sz > 256 * 1024) {
        fclose(fp);
        return NULL;
    }
    rewind(fp);
    char *buf = (char *)malloc((size_t)sz + 1);
    if (!buf) {
        fclose(fp);
        return NULL;
    }
    size_t n = fread(buf, 1, (size_t)sz, fp);
    fclose(fp);
    buf[n] = '\0';
    if (out_len) *out_len = n;
    return buf;
}

static int32_t open_authed_session(
    const char *host,
    int32_t port,
    const char *username,
    const char *password,
    const char *priv_key_path,
    const char *pub_key_path,
    const char *key_passphrase,
    int32_t timeout_sec,
    int *out_sock,
    LIBSSH2_SESSION **out_session,
    char **out_err
) {
    pthread_once(&g_libssh2_once, init_libssh2_global);
    if (out_sock) *out_sock = -1;
    if (out_session) *out_session = NULL;

    if (!host || !username || host[0] == '\0' || username[0] == '\0') {
        if (out_err) *out_err = dup_str("Missing SSH host or username.");
        return -1;
    }

    int32_t eff_timeout = timeout_sec > 0 ? timeout_sec : 15;
    int sock = connect_with_timeout(host, port > 0 ? port : 22, (eff_timeout < 8 ? eff_timeout : 8) * 1000);
    if (sock < 0) {
        if (out_err) *out_err = dup_str("SSH TCP connection failed or timed out.");
        return -2;
    }

    struct timeval tv;
    tv.tv_sec = eff_timeout;
    tv.tv_usec = 0;
    setsockopt(sock, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
    setsockopt(sock, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));

    char *pwd_copy = dup_str(password ? password : "");
    LIBSSH2_SESSION *session = libssh2_session_init_ex(NULL, NULL, NULL, (void *)pwd_copy);
    if (!session) {
        free(pwd_copy);
        close(sock);
        if (out_err) *out_err = dup_str("Failed to initialize libssh2 session.");
        return -3;
    }

    libssh2_session_set_blocking(session, 1);
    libssh2_session_set_timeout(session, (long)eff_timeout * 1000L);

    if (libssh2_session_handshake(session, sock) != 0) {
        char *err_msg = NULL;
        libssh2_session_last_error(session, &err_msg, NULL, 0);
        if (out_err) *out_err = dup_str(err_msg ? err_msg : "SSH handshake failed.");
        libssh2_session_free(session);
        free(pwd_copy);
        close(sock);
        return -4;
    }

    const char *auth_list = libssh2_userauth_list(session, username, (unsigned int)strlen(username));
    int allow_pubkey = (!auth_list || strstr(auth_list, "publickey") != NULL);
    int allow_password = (!auth_list || strstr(auth_list, "password") != NULL);
    int allow_kbdint = (!auth_list || strstr(auth_list, "keyboard-interactive") != NULL);

    int authed = 0;
    int has_password = (password && password[0] != '\0');
    const char *passphrase = (key_passphrase && key_passphrase[0] != '\0') ? key_passphrase : "";
    char pubkey_err[256] = {0};
    char pass_err[256] = {0};

    if (has_password && allow_password) {
        if (libssh2_userauth_password(session, username, password) == 0) {
            authed = 1;
        } else {
            char *e = NULL;
            libssh2_session_last_error(session, &e, NULL, 0);
            if (e) snprintf(pass_err, sizeof(pass_err), "%s", e);
        }
    }

    if (!authed && has_password && allow_kbdint) {
        if (libssh2_userauth_keyboard_interactive(session, username, kbd_interactive_cb) == 0) {
            authed = 1;
        } else if (pass_err[0] == '\0') {
            char *e = NULL;
            libssh2_session_last_error(session, &e, NULL, 0);
            if (e) snprintf(pass_err, sizeof(pass_err), "%s", e);
        }
    }

    if (!authed && allow_pubkey && priv_key_path && priv_key_path[0] != '\0') {
        size_t priv_len = 0;
        size_t pub_len = 0;
        char *priv_data = read_file_all(priv_key_path, &priv_len);
        char *pub_data = read_file_all(pub_key_path, &pub_len);
        if (priv_data && priv_len > 0) {
            if (libssh2_userauth_publickey_frommemory(
                    session,
                    username,
                    strlen(username),
                    pub_data,
                    pub_len,
                    priv_data,
                    priv_len,
                    passphrase
                ) == 0) {
                authed = 1;
            } else {
                char *e = NULL;
                libssh2_session_last_error(session, &e, NULL, 0);
                if (e) snprintf(pubkey_err, sizeof(pubkey_err), "%s", e);
            }
        }
        if (priv_data) free(priv_data);
        if (pub_data) free(pub_data);
    }

    free(pwd_copy);
    if (!authed) {
        char detail[640];
        if (!has_password && allow_password) {
            snprintf(detail, sizeof(detail), "SSH 公钥尚未在远端授权（%s），请输入 SSH 密码登录。", pubkey_err[0] ? pubkey_err : "key rejected");
        } else if (has_password && !allow_password && !allow_kbdint) {
            snprintf(detail, sizeof(detail), "远端 SSH 仅允许公钥登录 [%s]，请先添加公钥到远端 authorized_keys。", auth_list ? auth_list : "publickey");
        } else if (pass_err[0] != '\0') {
            snprintf(detail, sizeof(detail), "SSH 密码认证失败（%s），请核对用户名和密码。", pass_err);
        } else {
            snprintf(detail, sizeof(detail), "SSH 认证失败（%s），服务端允许: [%s]", pubkey_err[0] ? pubkey_err : "unknown", auth_list ? auth_list : "unknown");
        }
        if (out_err) *out_err = dup_str(detail);
        libssh2_session_disconnect(session, "Auth failed");
        libssh2_session_free(session);
        close(sock);
        return -5;
    }

    *out_sock = sock;
    *out_session = session;
    return 0;
}

// MARK: - Command Exec (with optional stdin)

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
) {
    if (out_exit_code) *out_exit_code = -1;
    if (out_stdout) *out_stdout = dup_str("");
    if (out_stderr) *out_stderr = dup_str("");

    if (!command || command[0] == '\0') {
        if (out_stderr) { free(*out_stderr); *out_stderr = dup_str("Missing remote command."); }
        return -1;
    }

    int sock = -1;
    LIBSSH2_SESSION *session = NULL;
    char *auth_err = NULL;
    int32_t rc = open_authed_session(host, port, username, password, priv_key_path, pub_key_path, key_passphrase, timeout_sec, &sock, &session, &auth_err);
    if (rc != 0) {
        if (out_stderr) { free(*out_stderr); *out_stderr = auth_err ? auth_err : dup_str("SSH connection failed."); }
        else if (auth_err) free(auth_err);
        return rc;
    }

    LIBSSH2_CHANNEL *channel = libssh2_channel_open_session(session);
    if (!channel) {
        if (out_stderr) { free(*out_stderr); *out_stderr = dup_str("Failed to open SSH exec channel."); }
        libssh2_session_disconnect(session, "Channel open failed");
        libssh2_session_free(session);
        close(sock);
        return -6;
    }

    if (libssh2_channel_exec(channel, command) != 0) {
        if (out_stderr) { free(*out_stderr); *out_stderr = dup_str("Failed to start remote SSH command."); }
        libssh2_channel_free(channel);
        libssh2_session_disconnect(session, "Exec failed");
        libssh2_session_free(session);
        close(sock);
        return -7;
    }

    if (stdin_data && stdin_len > 0) {
        int32_t written = 0;
        while (written < stdin_len) {
            ssize_t w = libssh2_channel_write(channel, stdin_data + written, (size_t)(stdin_len - written));
            if (w <= 0) break;
            written += (int32_t)w;
        }
        libssh2_channel_send_eof(channel);
    }

    DynBuf stdout_buf = { NULL, 0, 0 };
    DynBuf stderr_buf = { NULL, 0, 0 };
    char tmp[4096];

    while (1) {
        ssize_t n = libssh2_channel_read(channel, tmp, sizeof(tmp));
        if (n > 0) dynbuf_append(&stdout_buf, tmp, (size_t)n);
        else break;
    }
    while (1) {
        ssize_t n = libssh2_channel_read_stderr(channel, tmp, sizeof(tmp));
        if (n > 0) dynbuf_append(&stderr_buf, tmp, (size_t)n);
        else break;
    }

    libssh2_channel_close(channel);
    libssh2_channel_wait_closed(channel);
    int exit_status = libssh2_channel_get_exit_status(channel);
    libssh2_channel_free(channel);

    libssh2_session_disconnect(session, "Done");
    libssh2_session_free(session);
    close(sock);

    if (out_exit_code) *out_exit_code = exit_status;
    if (out_stdout) {
        free(*out_stdout);
        *out_stdout = stdout_buf.data ? stdout_buf.data : dup_str("");
    } else if (stdout_buf.data) {
        free(stdout_buf.data);
    }
    if (out_stderr) {
        free(*out_stderr);
        *out_stderr = stderr_buf.data ? stderr_buf.data : dup_str("");
    } else if (stderr_buf.data) {
        free(stderr_buf.data);
    }
    return 0;
}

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
) {
    return nd_ssh_exec_stdin(
        host, port, username, password, priv_key_path, pub_key_path, "",
        command, NULL, 0, timeout_sec, out_exit_code, out_stdout, out_stderr
    );
}

// MARK: - Interactive PTY Shell

typedef struct {
    int sock;
    LIBSSH2_SESSION *session;
    LIBSSH2_CHANNEL *channel;
    pthread_mutex_t lock;
    int closed;
} NDSshShell;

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
) {
    if (out_error) *out_error = NULL;
    int sock = -1;
    LIBSSH2_SESSION *session = NULL;
    char *auth_err = NULL;
    if (open_authed_session(host, port, username, password, priv_key_path, pub_key_path, key_passphrase, 15, &sock, &session, &auth_err) != 0) {
        if (out_error) *out_error = auth_err ? auth_err : dup_str("SSH connection failed.");
        else if (auth_err) free(auth_err);
        return NULL;
    }

    LIBSSH2_CHANNEL *channel = libssh2_channel_open_session(session);
    if (!channel) {
        if (out_error) *out_error = dup_str("Failed to open SSH shell channel.");
        libssh2_session_disconnect(session, "Channel failed");
        libssh2_session_free(session);
        close(sock);
        return NULL;
    }

    int c = cols > 10 ? cols : 80;
    int r = rows > 4 ? rows : 24;
    if (libssh2_channel_request_pty_ex(channel, "xterm-256color", 14, NULL, 0, c, r, 0, 0) != 0) {
        if (out_error) *out_error = dup_str("Failed to allocate remote PTY.");
        libssh2_channel_free(channel);
        libssh2_session_disconnect(session, "PTY failed");
        libssh2_session_free(session);
        close(sock);
        return NULL;
    }

    if (libssh2_channel_shell(channel) != 0) {
        if (out_error) *out_error = dup_str("Failed to start remote shell.");
        libssh2_channel_free(channel);
        libssh2_session_disconnect(session, "Shell failed");
        libssh2_session_free(session);
        close(sock);
        return NULL;
    }

    libssh2_session_set_blocking(session, 0);
    libssh2_keepalive_config(session, 1, 20);

    NDSshShell *sh = (NDSshShell *)calloc(1, sizeof(NDSshShell));
    sh->sock = sock;
    sh->session = session;
    sh->channel = channel;
    pthread_mutex_init(&sh->lock, NULL);
    sh->closed = 0;
    return (NDSshShellHandle)sh;
}

int32_t nd_ssh_shell_read(NDSshShellHandle handle, uint8_t *buf, int32_t buf_len, int32_t timeout_ms) {
    NDSshShell *sh = (NDSshShell *)handle;
    if (!sh || !buf || buf_len <= 0) return -1;

    pthread_mutex_lock(&sh->lock);
    if (sh->closed || !sh->channel) {
        pthread_mutex_unlock(&sh->lock);
        return -1;
    }
    ssize_t n = libssh2_channel_read(sh->channel, (char *)buf, (size_t)buf_len);
    if (n == LIBSSH2_ERROR_EAGAIN) {
        n = libssh2_channel_read_stderr(sh->channel, (char *)buf, (size_t)buf_len);
    }
    if (n > 0) {
        pthread_mutex_unlock(&sh->lock);
        return (int32_t)n;
    }
    if (n == 0 && libssh2_channel_eof(sh->channel)) {
        pthread_mutex_unlock(&sh->lock);
        return -1;
    }
    if (n < 0 && n != LIBSSH2_ERROR_EAGAIN) {
        pthread_mutex_unlock(&sh->lock);
        return -1;
    }
    int fd = sh->sock;
    pthread_mutex_unlock(&sh->lock);

    struct pollfd pfd;
    pfd.fd = fd;
    pfd.events = POLLIN;
    int prc = poll(&pfd, 1, timeout_ms > 0 ? timeout_ms : 25);
    if (prc <= 0) return 0;

    pthread_mutex_lock(&sh->lock);
    if (sh->closed || !sh->channel) {
        pthread_mutex_unlock(&sh->lock);
        return -1;
    }
    n = libssh2_channel_read(sh->channel, (char *)buf, (size_t)buf_len);
    if (n == LIBSSH2_ERROR_EAGAIN) {
        n = libssh2_channel_read_stderr(sh->channel, (char *)buf, (size_t)buf_len);
    }
    int is_eof = libssh2_channel_eof(sh->channel);
    pthread_mutex_unlock(&sh->lock);

    if (n > 0) return (int32_t)n;
    if (n == LIBSSH2_ERROR_EAGAIN) return 0;
    if (n == 0 && is_eof) return -1;
    return n < 0 ? -1 : 0;
}

int32_t nd_ssh_shell_write(NDSshShellHandle handle, const uint8_t *data, int32_t len) {
    NDSshShell *sh = (NDSshShell *)handle;
    if (!sh || !data || len <= 0) return -1;

    pthread_mutex_lock(&sh->lock);
    if (sh->closed || !sh->channel) {
        pthread_mutex_unlock(&sh->lock);
        return -1;
    }
    int32_t total = 0;
    int tries = 0;
    while (total < len && tries < 80) {
        ssize_t w = libssh2_channel_write(sh->channel, (const char *)(data + total), (size_t)(len - total));
        if (w > 0) {
            total += (int32_t)w;
        } else if (w == LIBSSH2_ERROR_EAGAIN) {
            tries++;
            struct pollfd pfd = { sh->sock, POLLOUT, 0 };
            poll(&pfd, 1, 15);
        } else {
            pthread_mutex_unlock(&sh->lock);
            return -1;
        }
    }
    pthread_mutex_unlock(&sh->lock);
    return total;
}

int32_t nd_ssh_shell_resize(NDSshShellHandle handle, int32_t cols, int32_t rows) {
    NDSshShell *sh = (NDSshShell *)handle;
    if (!sh || cols <= 0 || rows <= 0) return -1;

    pthread_mutex_lock(&sh->lock);
    if (sh->closed || !sh->channel) {
        pthread_mutex_unlock(&sh->lock);
        return -1;
    }
    int rc = libssh2_channel_request_pty_size(sh->channel, cols, rows);
    if (rc == LIBSSH2_ERROR_EAGAIN) {
        struct pollfd pfd = { sh->sock, POLLOUT | POLLIN, 0 };
        poll(&pfd, 1, 40);
        rc = libssh2_channel_request_pty_size(sh->channel, cols, rows);
    }
    pthread_mutex_unlock(&sh->lock);
    return rc == 0 ? 0 : -1;
}

void nd_ssh_shell_close(NDSshShellHandle handle) {
    NDSshShell *sh = (NDSshShell *)handle;
    if (!sh) return;
    pthread_mutex_lock(&sh->lock);
    sh->closed = 1;
    if (sh->channel) {
        libssh2_channel_close(sh->channel);
        libssh2_channel_free(sh->channel);
        sh->channel = NULL;
    }
    if (sh->session) {
        libssh2_session_disconnect(sh->session, "Closed");
        libssh2_session_free(sh->session);
        sh->session = NULL;
    }
    if (sh->sock >= 0) {
        close(sh->sock);
        sh->sock = -1;
    }
    pthread_mutex_unlock(&sh->lock);
    pthread_mutex_destroy(&sh->lock);
    free(sh);
}

// MARK: - Local TCP Port Forwarding (-L)

#define MAX_FWD_CONNS 16

typedef struct {
    int client_fd;
    LIBSSH2_CHANNEL *channel;
} FwdConn;

typedef struct {
    int ssh_sock;
    int listen_fd;
    LIBSSH2_SESSION *session;
    char remote_host[256];
    int32_t remote_port;
    volatile int stop_flag;
    volatile int running;
    pthread_t thread;
} NDSshForward;

static void *forward_thread_main(void *arg) {
    NDSshForward *fwd = (NDSshForward *)arg;
    FwdConn conns[MAX_FWD_CONNS];
    memset(conns, 0, sizeof(conns));
    for (int i = 0; i < MAX_FWD_CONNS; i++) conns[i].client_fd = -1;

    libssh2_session_set_blocking(fwd->session, 0);
    libssh2_keepalive_config(fwd->session, 1, 20);
    uint64_t last_ka = now_ms();
    char buf[16384];

    while (!fwd->stop_flag) {
        struct pollfd pfds[MAX_FWD_CONNS + 2];
        int nfds = 0;

        pfds[nfds].fd = fwd->listen_fd;
        pfds[nfds].events = POLLIN;
        nfds++;

        pfds[nfds].fd = fwd->ssh_sock;
        pfds[nfds].events = POLLIN;
        nfds++;

        int map_idx[MAX_FWD_CONNS];
        for (int i = 0; i < MAX_FWD_CONNS; i++) {
            if (conns[i].client_fd >= 0) {
                map_idx[nfds - 2] = i;
                pfds[nfds].fd = conns[i].client_fd;
                pfds[nfds].events = POLLIN;
                nfds++;
            }
        }

        poll(pfds, (nfds_t)nfds, 25);
        if (fwd->stop_flag) break;

        // Keepalive ping every 20s
        if (now_ms() - last_ka > 20000) {
            int next_sec = 0;
            libssh2_keepalive_send(fwd->session, &next_sec);
            last_ka = now_ms();
        }

        // Accept new local TCP clients
        if (pfds[0].revents & POLLIN) {
            struct sockaddr_in caddr;
            socklen_t clen = sizeof(caddr);
            int cfd = accept(fwd->listen_fd, (struct sockaddr *)&caddr, &clen);
            if (cfd >= 0) {
                set_nosigpipe(cfd);
                int slot = -1;
                for (int i = 0; i < MAX_FWD_CONNS; i++) {
                    if (conns[i].client_fd < 0) { slot = i; break; }
                }
                if (slot < 0) {
                    close(cfd);
                } else {
                    libssh2_session_set_blocking(fwd->session, 1);
                    LIBSSH2_CHANNEL *ch = libssh2_channel_direct_tcpip_ex(
                        fwd->session,
                        fwd->remote_host,
                        fwd->remote_port,
                        "127.0.0.1",
                        ntohs(caddr.sin_port)
                    );
                    libssh2_session_set_blocking(fwd->session, 0);
                    if (!ch) {
                        close(cfd);
                    } else {
                        int fl = fcntl(cfd, F_GETFL, 0);
                        if (fl >= 0) fcntl(cfd, F_SETFL, fl | O_NONBLOCK);
                        conns[slot].client_fd = cfd;
                        conns[slot].channel = ch;
                    }
                }
            }
        }

        // Pump data both ways for active connections
        for (int i = 0; i < MAX_FWD_CONNS; i++) {
            if (conns[i].client_fd < 0 || !conns[i].channel) continue;
            int drop = 0;

            // Local -> SSH
            ssize_t r = recv(conns[i].client_fd, buf, sizeof(buf), 0);
            if (r > 0) {
                ssize_t off = 0;
                int tries = 0;
                while (off < r && tries < 200) {
                    ssize_t w = libssh2_channel_write(conns[i].channel, buf + off, (size_t)(r - off));
                    if (w > 0) off += w;
                    else if (w == LIBSSH2_ERROR_EAGAIN) {
                        tries++;
                        struct pollfd sp = { fwd->ssh_sock, POLLOUT, 0 };
                        poll(&sp, 1, 10);
                    } else {
                        drop = 1;
                        break;
                    }
                }
            } else if (r == 0 || (r < 0 && errno != EAGAIN && errno != EWOULDBLOCK)) {
                drop = 1;
            }

            // SSH -> Local
            if (!drop) {
                for (int round = 0; round < 8; round++) {
                    ssize_t sr = libssh2_channel_read(conns[i].channel, buf, sizeof(buf));
                    if (sr > 0) {
                        ssize_t off = 0;
                        int tries = 0;
                        while (off < sr && tries < 200) {
                            ssize_t sw = send(conns[i].client_fd, buf + off, (size_t)(sr - off), 0);
                            if (sw > 0) off += sw;
                            else if (sw < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
                                tries++;
                                struct pollfd cp = { conns[i].client_fd, POLLOUT, 0 };
                                poll(&cp, 1, 10);
                            } else {
                                drop = 1;
                                break;
                            }
                        }
                        if (drop) break;
                    } else if (sr == LIBSSH2_ERROR_EAGAIN) {
                        break;
                    } else if (sr == 0) {
                        if (libssh2_channel_eof(conns[i].channel)) drop = 1;
                        break;
                    } else {
                        drop = 1;
                        break;
                    }
                }
            }

            if (drop) {
                libssh2_channel_close(conns[i].channel);
                libssh2_channel_free(conns[i].channel);
                close(conns[i].client_fd);
                conns[i].client_fd = -1;
                conns[i].channel = NULL;
            }
        }
    }

    for (int i = 0; i < MAX_FWD_CONNS; i++) {
        if (conns[i].channel) {
            libssh2_channel_close(conns[i].channel);
            libssh2_channel_free(conns[i].channel);
        }
        if (conns[i].client_fd >= 0) close(conns[i].client_fd);
    }

    fwd->running = 0;
    return NULL;
}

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
) {
    if (out_error) *out_error = NULL;
    if (local_port <= 0 || local_port > 65535 || !remote_host || remote_host[0] == '\0' || remote_port <= 0 || remote_port > 65535) {
        if (out_error) *out_error = dup_str("Invalid local or remote port forward parameters.");
        return NULL;
    }

    int listen_fd = socket(AF_INET, SOCK_STREAM, 0);
    if (listen_fd < 0) {
        if (out_error) *out_error = dup_str("Failed to create local forward socket.");
        return NULL;
    }
    set_nosigpipe(listen_fd);
    int one = 1;
    setsockopt(listen_fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));

    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_port = htons((uint16_t)local_port);
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    if (bind(listen_fd, (struct sockaddr *)&addr, sizeof(addr)) != 0 || listen(listen_fd, 16) != 0) {
        char msg[128];
        snprintf(msg, sizeof(msg), "Local port %d is already in use.", local_port);
        if (out_error) *out_error = dup_str(msg);
        close(listen_fd);
        return NULL;
    }
    int fl = fcntl(listen_fd, F_GETFL, 0);
    if (fl >= 0) fcntl(listen_fd, F_SETFL, fl | O_NONBLOCK);

    int ssh_sock = -1;
    LIBSSH2_SESSION *session = NULL;
    char *auth_err = NULL;
    if (open_authed_session(ssh_host, ssh_port, username, password, priv_key_path, pub_key_path, key_passphrase, 15, &ssh_sock, &session, &auth_err) != 0) {
        if (out_error) *out_error = auth_err ? auth_err : dup_str("SSH connection failed.");
        else if (auth_err) free(auth_err);
        close(listen_fd);
        return NULL;
    }

    NDSshForward *fwd = (NDSshForward *)calloc(1, sizeof(NDSshForward));
    fwd->ssh_sock = ssh_sock;
    fwd->listen_fd = listen_fd;
    fwd->session = session;
    snprintf(fwd->remote_host, sizeof(fwd->remote_host), "%s", remote_host);
    fwd->remote_port = remote_port;
    fwd->stop_flag = 0;
    fwd->running = 1;

    if (pthread_create(&fwd->thread, NULL, forward_thread_main, fwd) != 0) {
        if (out_error) *out_error = dup_str("Failed to start port forward thread.");
        libssh2_session_disconnect(session, "Thread failed");
        libssh2_session_free(session);
        close(ssh_sock);
        close(listen_fd);
        free(fwd);
        return NULL;
    }
    return (NDSshForwardHandle)fwd;
}

int32_t nd_ssh_forward_is_running(NDSshForwardHandle handle) {
    NDSshForward *fwd = (NDSshForward *)handle;
    return (fwd && fwd->running) ? 1 : 0;
}

void nd_ssh_forward_stop(NDSshForwardHandle handle) {
    NDSshForward *fwd = (NDSshForward *)handle;
    if (!fwd) return;
    fwd->stop_flag = 1;
    pthread_join(fwd->thread, NULL);
    if (fwd->listen_fd >= 0) close(fwd->listen_fd);
    if (fwd->session) {
        libssh2_session_set_blocking(fwd->session, 1);
        libssh2_session_disconnect(fwd->session, "Forward stopped");
        libssh2_session_free(fwd->session);
    }
    if (fwd->ssh_sock >= 0) close(fwd->ssh_sock);
    free(fwd);
}

// MARK: - SFTP Operations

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
) {
    if (out_json) *out_json = NULL;
    if (out_error) *out_error = NULL;

    int sock = -1;
    LIBSSH2_SESSION *session = NULL;
    char *auth_err = NULL;
    int32_t rc = open_authed_session(host, port, username, password, priv_key_path, pub_key_path, key_passphrase, 18, &sock, &session, &auth_err);
    if (rc != 0) {
        if (out_error) *out_error = auth_err ? auth_err : dup_str("SSH connection failed.");
        else if (auth_err) free(auth_err);
        return rc;
    }

    LIBSSH2_SFTP *sftp = libssh2_sftp_init(session);
    if (!sftp) {
        if (out_error) *out_error = dup_str("Failed to initialize SFTP subsystem.");
        libssh2_session_disconnect(session, "SFTP init failed");
        libssh2_session_free(session);
        close(sock);
        return -6;
    }

    char resolved[1024];
    const char *req_path = (remote_path && remote_path[0] != '\0' && strcmp(remote_path, "~") != 0) ? remote_path : ".";
    int rlen = libssh2_sftp_realpath(sftp, req_path, resolved, sizeof(resolved) - 1);
    if (rlen > 0) {
        resolved[rlen] = '\0';
    } else {
        snprintf(resolved, sizeof(resolved), "%s", req_path);
    }

    LIBSSH2_SFTP_HANDLE *dir = libssh2_sftp_opendir(sftp, resolved);
    if (!dir) {
        if (out_error) *out_error = dup_str("Failed to open remote directory.");
        libssh2_sftp_shutdown(sftp);
        libssh2_session_disconnect(session, "SFTP opendir failed");
        libssh2_session_free(session);
        close(sock);
        return -7;
    }

    DynBuf json = { NULL, 0, 0 };
    dynbuf_append_str(&json, "{\"path\":");
    dynbuf_append_json_escaped(&json, resolved);
    dynbuf_append_str(&json, ",\"entries\":[");

    char name[512];
    LIBSSH2_SFTP_ATTRIBUTES attrs;
    int first = 1;
    int count = 0;

    while (count < 1000) {
        memset(&attrs, 0, sizeof(attrs));
        int n = libssh2_sftp_readdir(dir, name, sizeof(name) - 1, &attrs);
        if (n <= 0) break;
        name[n] = '\0';
        if (strcmp(name, ".") == 0 || strcmp(name, "..") == 0) continue;

        int is_dir = (attrs.flags & LIBSSH2_SFTP_ATTR_PERMISSIONS) && LIBSSH2_SFTP_S_ISDIR(attrs.permissions);
        uint64_t size = (attrs.flags & LIBSSH2_SFTP_ATTR_SIZE) ? (uint64_t)attrs.filesize : 0;
        uint64_t mtime = (attrs.flags & LIBSSH2_SFTP_ATTR_ACMODTIME) ? (uint64_t)attrs.mtime : 0;
        uint32_t perms = (attrs.flags & LIBSSH2_SFTP_ATTR_PERMISSIONS) ? (uint32_t)(attrs.permissions & 07777) : 0;

        if (!first) dynbuf_append(&json, ",", 1);
        first = 0;
        dynbuf_append_str(&json, "{\"name\":");
        dynbuf_append_json_escaped(&json, name);
        char tail[128];
        snprintf(tail, sizeof(tail), ",\"is_dir\":%s,\"size\":%llu,\"mtime\":%llu,\"perms\":%u}",
                 is_dir ? "true" : "false",
                 (unsigned long long)size,
                 (unsigned long long)mtime,
                 perms);
        dynbuf_append_str(&json, tail);
        count++;
    }
    dynbuf_append_str(&json, "]}");

    libssh2_sftp_closedir(dir);
    libssh2_sftp_shutdown(sftp);
    libssh2_session_disconnect(session, "Done");
    libssh2_session_free(session);
    close(sock);

    if (out_json) *out_json = json.data ? json.data : dup_str("{\"path\":\"/\",\"entries\":[]}");
    else if (json.data) free(json.data);
    return 0;
}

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
) {
    if (out_error) *out_error = NULL;
    if (!remote_path || !local_path) return -1;

    int sock = -1;
    LIBSSH2_SESSION *session = NULL;
    char *auth_err = NULL;
    int32_t rc = open_authed_session(host, port, username, password, priv_key_path, pub_key_path, key_passphrase, 60, &sock, &session, &auth_err);
    if (rc != 0) {
        if (out_error) *out_error = auth_err ? auth_err : dup_str("SSH connection failed.");
        else if (auth_err) free(auth_err);
        return rc;
    }

    LIBSSH2_SFTP *sftp = libssh2_sftp_init(session);
    if (!sftp) {
        if (out_error) *out_error = dup_str("SFTP init failed.");
        libssh2_session_disconnect(session, "SFTP failed");
        libssh2_session_free(session);
        close(sock);
        return -6;
    }

    LIBSSH2_SFTP_HANDLE *rf = libssh2_sftp_open(sftp, remote_path, LIBSSH2_FXF_READ, 0);
    if (!rf) {
        if (out_error) *out_error = dup_str("Cannot open remote file for reading.");
        libssh2_sftp_shutdown(sftp);
        libssh2_session_disconnect(session, "Done");
        libssh2_session_free(session);
        close(sock);
        return -7;
    }

    FILE *lf = fopen(local_path, "wb");
    if (!lf) {
        if (out_error) *out_error = dup_str("Cannot open local destination file.");
        libssh2_sftp_close(rf);
        libssh2_sftp_shutdown(sftp);
        libssh2_session_disconnect(session, "Done");
        libssh2_session_free(session);
        close(sock);
        return -8;
    }

    char buf[32768];
    int32_t result = 0;
    while (1) {
        ssize_t n = libssh2_sftp_read(rf, buf, sizeof(buf));
        if (n > 0) {
            if (fwrite(buf, 1, (size_t)n, lf) != (size_t)n) {
                result = -9;
                if (out_error) *out_error = dup_str("Local write failed.");
                break;
            }
        } else if (n == 0) {
            break;
        } else {
            result = -10;
            if (out_error) *out_error = dup_str("Remote SFTP read error.");
            break;
        }
    }

    fclose(lf);
    libssh2_sftp_close(rf);
    libssh2_sftp_shutdown(sftp);
    libssh2_session_disconnect(session, "Done");
    libssh2_session_free(session);
    close(sock);
    return result;
}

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
) {
    if (out_error) *out_error = NULL;
    if (!local_path || !remote_path) return -1;

    FILE *lf = fopen(local_path, "rb");
    if (!lf) {
        if (out_error) *out_error = dup_str("Cannot open local file for upload.");
        return -2;
    }

    int sock = -1;
    LIBSSH2_SESSION *session = NULL;
    char *auth_err = NULL;
    int32_t rc = open_authed_session(host, port, username, password, priv_key_path, pub_key_path, key_passphrase, 60, &sock, &session, &auth_err);
    if (rc != 0) {
        fclose(lf);
        if (out_error) *out_error = auth_err ? auth_err : dup_str("SSH connection failed.");
        else if (auth_err) free(auth_err);
        return rc;
    }

    LIBSSH2_SFTP *sftp = libssh2_sftp_init(session);
    if (!sftp) {
        fclose(lf);
        if (out_error) *out_error = dup_str("SFTP init failed.");
        libssh2_session_disconnect(session, "SFTP failed");
        libssh2_session_free(session);
        close(sock);
        return -6;
    }

    LIBSSH2_SFTP_HANDLE *rf = libssh2_sftp_open(
        sftp,
        remote_path,
        LIBSSH2_FXF_WRITE | LIBSSH2_FXF_CREAT | LIBSSH2_FXF_TRUNC,
        0644
    );
    if (!rf) {
        fclose(lf);
        if (out_error) *out_error = dup_str("Cannot open remote file for writing.");
        libssh2_sftp_shutdown(sftp);
        libssh2_session_disconnect(session, "Done");
        libssh2_session_free(session);
        close(sock);
        return -7;
    }

    char buf[32768];
    int32_t result = 0;
    while (1) {
        size_t n = fread(buf, 1, sizeof(buf), lf);
        if (n == 0) break;
        size_t off = 0;
        while (off < n) {
            ssize_t w = libssh2_sftp_write(rf, buf + off, n - off);
            if (w <= 0) {
                result = -9;
                if (out_error) *out_error = dup_str("Remote SFTP write error.");
                break;
            }
            off += (size_t)w;
        }
        if (result != 0) break;
    }

    fclose(lf);
    libssh2_sftp_close(rf);
    libssh2_sftp_shutdown(sftp);
    libssh2_session_disconnect(session, "Done");
    libssh2_session_free(session);
    close(sock);
    return result;
}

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
) {
    if (out_error) *out_error = NULL;
    int sock = -1;
    LIBSSH2_SESSION *session = NULL;
    char *auth_err = NULL;
    int32_t rc = open_authed_session(host, port, username, password, priv_key_path, pub_key_path, key_passphrase, 15, &sock, &session, &auth_err);
    if (rc != 0) {
        if (out_error) *out_error = auth_err;
        else if (auth_err) free(auth_err);
        return rc;
    }
    LIBSSH2_SFTP *sftp = libssh2_sftp_init(session);
    if (!sftp) {
        if (out_error) *out_error = dup_str("SFTP init failed.");
        libssh2_session_disconnect(session, "Done");
        libssh2_session_free(session);
        close(sock);
        return -6;
    }
    int mk = libssh2_sftp_mkdir(sftp, remote_path, 0755);
    if (mk != 0 && out_error) *out_error = dup_str("Failed to create remote directory.");
    libssh2_sftp_shutdown(sftp);
    libssh2_session_disconnect(session, "Done");
    libssh2_session_free(session);
    close(sock);
    return mk == 0 ? 0 : -7;
}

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
) {
    if (out_error) *out_error = NULL;
    int sock = -1;
    LIBSSH2_SESSION *session = NULL;
    char *auth_err = NULL;
    int32_t rc = open_authed_session(host, port, username, password, priv_key_path, pub_key_path, key_passphrase, 15, &sock, &session, &auth_err);
    if (rc != 0) {
        if (out_error) *out_error = auth_err;
        else if (auth_err) free(auth_err);
        return rc;
    }
    LIBSSH2_SFTP *sftp = libssh2_sftp_init(session);
    if (!sftp) {
        if (out_error) *out_error = dup_str("SFTP init failed.");
        libssh2_session_disconnect(session, "Done");
        libssh2_session_free(session);
        close(sock);
        return -6;
    }
    int del = is_dir ? libssh2_sftp_rmdir(sftp, remote_path) : libssh2_sftp_unlink(sftp, remote_path);
    if (del != 0 && out_error) *out_error = dup_str(is_dir ? "Failed to remove directory (must be empty)." : "Failed to delete file.");
    libssh2_sftp_shutdown(sftp);
    libssh2_session_disconnect(session, "Done");
    libssh2_session_free(session);
    close(sock);
    return del == 0 ? 0 : -7;
}
