/*
 * Sideglide native shim: the smallest Linux interop layer the Blood code needs.
 *
 * It provides only:
 *   - OpenSSL TLS 1.2+ server/client connections with SHA-256 certificate pinning
 *   - OS random bytes, SHA-256 and HMAC-SHA-256
 *   - self-signed device certificate generation (ECDSA P-256)
 *   - plain sockets (TCP/UDP/Unix) and poll-based reads with timeouts
 *   - a monotonic clock
 *
 * No protocol, pairing, layout or input logic lives here. That lives in Blood.
 *
 * Socket API convention: IP addresses and paths are passed as byte slices (not NUL
 * terminated). Output fingerprint buffers are 65 bytes (64 hex chars + NUL).
 */
#define _GNU_SOURCE
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/random.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <sys/un.h>
#include <time.h>
#include <unistd.h>

#include <openssl/err.h>
#include <openssl/evp.h>
#include <openssl/hmac.h>
#include <openssl/pem.h>
#include <openssl/rand.h>
#include <openssl/sha.h>
#include <openssl/ssl.h>
#include <openssl/x509.h>
#include <openssl/x509v3.h>

#define SG_IO_TIMEOUT_MS 5000

/* A peer can close its socket between our recv and our reply write. Without
 * this, that write raises SIGPIPE and ends the daemon process. */
__attribute__((constructor)) static void sg_ignore_sigpipe(void) {
    signal(SIGPIPE, SIG_IGN);
}

/* ---------- small helpers ---------- */

static int copy_cstr(const uint8_t *src, size_t len, char *dst, size_t cap) {
    if (len + 1 > cap) return -1;
    memcpy(dst, src, len);
    dst[len] = '\0';
    return 0;
}

static uint64_t mono_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000u + (uint64_t)(ts.tv_nsec / 1000000);
}

static void set_socket_timeouts(int fd, int ms) {
    struct timeval tv;
    tv.tv_sec = ms / 1000;
    tv.tv_usec = (ms % 1000) * 1000;
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));
}

/* ---------- clock / crypto ---------- */

uint64_t sg_now_ms(void) { return mono_ms(); }

void sg_sleep_ms(int ms) {
    if (ms <= 0) return;
    struct timespec ts;
    ts.tv_sec = ms / 1000;
    ts.tv_nsec = (long)(ms % 1000) * 1000000L;
    nanosleep(&ts, NULL);
}

int sg_rand(uint8_t *out, size_t n) {
    size_t got = 0;
    while (got < n) {
        ssize_t r = getrandom(out + got, n - got, 0);
        if (r < 0) {
            if (errno == EINTR) continue;
            return -1;
        }
        got += (size_t)r;
    }
    return 0;
}

int sg_sha256(const uint8_t *data, size_t len, uint8_t *out) {
    unsigned int olen = 0;
    if (EVP_Digest(data, len, out, &olen, EVP_sha256(), NULL) != 1) return -1;
    return olen == 32 ? 0 : -1;
}

int sg_hmac_sha256(const uint8_t *key, size_t klen, const uint8_t *data, size_t dlen, uint8_t *out) {
    unsigned int olen = 0;
    if (klen > (size_t)0x7fffffff || dlen > (size_t)0x7fffffff) return -1;
    if (HMAC(EVP_sha256(), key, (int)klen, data, dlen, out, &olen) == NULL) return -1;
    return olen == 32 ? 0 : -1;
}

/* ---------- certificate identity ---------- */

static void fp_hex(X509 *cert, char *out) {
    unsigned char md[32];
    unsigned int len = 0;
    out[0] = '\0';
    if (X509_digest(cert, EVP_sha256(), md, &len) != 1 || len != 32) return;
    static const char hexd[] = "0123456789abcdef";
    for (int i = 0; i < 32; i++) {
        out[i * 2] = hexd[md[i] >> 4];
        out[i * 2 + 1] = hexd[md[i] & 15];
    }
    out[64] = '\0';
}

static X509 *make_self_signed(EVP_PKEY *pkey) {
    X509 *x = X509_new();
    if (!x) return NULL;
    X509_set_version(x, 2);
    uint8_t serial[16];
    if (sg_rand(serial, sizeof(serial)) != 0) { X509_free(x); return NULL; }
    serial[0] &= 0x7f;
    serial[0] |= 0x01;
    BIGNUM *bn = BN_bin2bn(serial, sizeof(serial), NULL);
    if (!bn) { X509_free(x); return NULL; }
    ASN1_INTEGER *ai = BN_to_ASN1_INTEGER(bn, NULL);
    BN_free(bn);
    if (!ai) { X509_free(x); return NULL; }
    X509_set_serialNumber(x, ai);
    ASN1_INTEGER_free(ai);
    X509_gmtime_adj(X509_getm_notBefore(x), -86400);
    X509_gmtime_adj(X509_getm_notAfter(x), 60L * 60 * 24 * 3650);
    X509_NAME *name = (X509_NAME *)X509_get_subject_name(x);
    X509_NAME_add_entry_by_txt(name, "CN", MBSTRING_ASC, (const unsigned char *)"Sideglide Device", -1, -1, 0);
    X509_set_issuer_name(x, name);
    if (X509_set_pubkey(x, pkey) != 1) { X509_free(x); return NULL; }
    X509V3_CTX ctx;
    X509V3_set_ctx_nodb(&ctx);
    X509V3_set_ctx(&ctx, x, x, NULL, NULL, 0);
    static const struct { int nid; const char *val; } exts[] = {
        { NID_basic_constraints, "critical,CA:FALSE" },
        { NID_key_usage, "critical,digitalSignature,keyEncipherment" },
        { NID_ext_key_usage, "serverAuth,clientAuth" },
        { NID_subject_key_identifier, "hash" },
    };
    for (size_t i = 0; i < sizeof(exts) / sizeof(exts[0]); i++) {
        X509_EXTENSION *ex = X509V3_EXT_conf_nid(NULL, &ctx, exts[i].nid, exts[i].val);
        if (ex) { X509_add_ext(x, ex, -1); X509_EXTENSION_free(ex); }
    }
    if (X509_sign(x, pkey, EVP_sha256()) <= 0) { X509_free(x); return NULL; }
    return x;
}

static int write_all_fd(int fd, const uint8_t *buf, size_t len) {
    size_t off = 0;
    while (off < len) {
        ssize_t w = write(fd, buf + off, len - off);
        if (w < 0) {
            if (errno == EINTR) continue;
            return -1;
        }
        off += (size_t)w;
    }
    return 0;
}

/* Load the device certificate, or generate and store one. Writes its SHA-256 fingerprint hex. */
int sg_identity(const uint8_t *cert_p, size_t cert_len, const uint8_t *key_p, size_t key_len, uint8_t *fp_out) {
    char cert_path[512], key_path[512];
    if (copy_cstr(cert_p, cert_len, cert_path, sizeof(cert_path)) != 0) return -1;
    if (copy_cstr(key_p, key_len, key_path, sizeof(key_path)) != 0) return -1;
    if (access(cert_path, R_OK) == 0 && access(key_path, R_OK) == 0) {
        FILE *f = fopen(cert_path, "rb");
        if (!f) return -1;
        X509 *cert = PEM_read_X509(f, NULL, NULL, NULL);
        fclose(f);
        if (!cert) return -1;
        fp_hex(cert, (char *)fp_out);
        X509_free(cert);
        return fp_out[0] ? 0 : -1;
    }
    EVP_PKEY *pkey = EVP_EC_gen("P-256");
    if (!pkey) return -1;
    X509 *cert = make_self_signed(pkey);
    if (!cert) { EVP_PKEY_free(pkey); return -1; }
    BIO *cb = BIO_new(BIO_s_mem());
    BIO *kb = BIO_new(BIO_s_mem());
    int ok = 0;
    if (cb && kb && PEM_write_bio_X509(cb, cert) == 1 && PEM_write_bio_PrivateKey(kb, pkey, NULL, NULL, 0, NULL, NULL) == 1) {
        char *cdata = NULL, *kdata = NULL;
        long clen = BIO_get_mem_data(cb, &cdata);
        long klen = BIO_get_mem_data(kb, &kdata);
        int cfd = open(cert_path, O_WRONLY | O_CREAT | O_TRUNC, 0644);
        int kfd = open(key_path, O_WRONLY | O_CREAT | O_TRUNC, 0600);
        if (cfd >= 0 && kfd >= 0 && write_all_fd(cfd, (const uint8_t *)cdata, (size_t)clen) == 0 &&
            write_all_fd(kfd, (const uint8_t *)kdata, (size_t)klen) == 0) {
            fchmod(kfd, 0600);
            ok = 1;
        }
        if (cfd >= 0) close(cfd);
        if (kfd >= 0) close(kfd);
        if (ok) fp_hex(cert, (char *)fp_out);
    }
    BIO_free(cb);
    BIO_free(kb);
    X509_free(cert);
    EVP_PKEY_free(pkey);
    return ok ? 0 : -1;
}

/* ---------- sockets ---------- */

static int fill_addr(const uint8_t *ip, size_t len, uint16_t port, struct sockaddr_in *sa) {
    memset(sa, 0, sizeof(*sa));
    sa->sin_family = AF_INET;
    sa->sin_port = htons(port);
    if (len == 0) {
        sa->sin_addr.s_addr = htonl(INADDR_ANY);
        return 0;
    }
    char buf[64];
    if (copy_cstr(ip, len, buf, sizeof(buf)) != 0) return -1;
    if (inet_pton(AF_INET, buf, &sa->sin_addr) != 1) return -1;
    return 0;
}

int sg_net_listen(const uint8_t *ip, size_t ip_len, uint16_t port) {
    struct sockaddr_in sa;
    if (fill_addr(ip, ip_len, port, &sa) != 0) return -1;
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return -1;
    int one = 1;
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
    if (bind(fd, (struct sockaddr *)&sa, sizeof(sa)) != 0 || listen(fd, 16) != 0) {
        close(fd);
        return -1;
    }
    return fd;
}

/* Returns new fd, -1 on error, -2 on timeout. */
int sg_net_accept(int listen_fd, int timeout_ms) {
    struct pollfd p = { .fd = listen_fd, .events = POLLIN, .revents = 0 };
    int r = poll(&p, 1, timeout_ms);
    if (r == 0) return -2;
    if (r < 0) return errno == EINTR ? -2 : -1;
    int fd = accept(listen_fd, NULL, NULL);
    if (fd < 0) return -1;
    int one = 1;
    setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
    setsockopt(fd, SOL_SOCKET, SO_KEEPALIVE, &one, sizeof(one));
    set_socket_timeouts(fd, SG_IO_TIMEOUT_MS);
    return fd;
}

int sg_net_connect(const uint8_t *ip, size_t ip_len, uint16_t port, int timeout_ms) {
    struct sockaddr_in sa;
    if (fill_addr(ip, ip_len, port, &sa) != 0) return -1;
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return -1;
    int flags = fcntl(fd, F_GETFL, 0);
    fcntl(fd, F_SETFL, flags | O_NONBLOCK);
    int r = connect(fd, (struct sockaddr *)&sa, sizeof(sa));
    if (r != 0 && errno != EINPROGRESS) { close(fd); return -1; }
    if (r != 0) {
        struct pollfd p = { .fd = fd, .events = POLLOUT, .revents = 0 };
        int pr = poll(&p, 1, timeout_ms);
        if (pr <= 0) { close(fd); return -1; }
        int err = 0;
        socklen_t elen = sizeof(err);
        if (getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &elen) != 0 || err != 0) { close(fd); return -1; }
    }
    fcntl(fd, F_SETFL, flags);
    int one = 1;
    setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
    setsockopt(fd, SOL_SOCKET, SO_KEEPALIVE, &one, sizeof(one));
    set_socket_timeouts(fd, SG_IO_TIMEOUT_MS);
    return fd;
}

/* ---------- TLS ---------- */

typedef struct {
    SSL *ssl;
    int fd;
} sg_conn;

static int tls_load_identity(SSL_CTX *ctx, const char *cert_path, const char *key_path) {
    if (SSL_CTX_use_certificate_chain_file(ctx, cert_path) != 1) return -1;
    if (SSL_CTX_use_PrivateKey_file(ctx, key_path, SSL_FILETYPE_PEM) != 1) return -1;
    if (SSL_CTX_check_private_key(ctx) != 1) return -1;
    return 0;
}

static void tls_paths(const uint8_t *c, size_t clen, const uint8_t *k, size_t klen, char *cert, char *key, size_t cap) {
    cert[0] = '\0';
    key[0] = '\0';
    copy_cstr(c, clen, cert, cap);
    copy_cstr(k, klen, key, cap);
}

static int always_ok(int preverify_ok, X509_STORE_CTX *ctx) {
    (void)preverify_ok;
    (void)ctx;
    return 1; /* trust decision is SHA-256 fingerprint pinning below, not a CA chain */
}

/* Returns opaque handle (0 on failure). peer_fp receives the peer certificate fingerprint. */
uint64_t sg_tls_accept(int fd, const uint8_t *cert_b, size_t cert_len, const uint8_t *key_b, size_t key_len, uint8_t *peer_fp) {
    char cert[512], key[512];
    tls_paths(cert_b, cert_len, key_b, key_len, cert, key, sizeof(cert));
    if (!cert[0] || !key[0]) return 0;
    SSL_CTX *ctx = SSL_CTX_new(TLS_server_method());
    if (!ctx) return 0;
    uint64_t out = 0;
    SSL *ssl = NULL;
    if (SSL_CTX_set_min_proto_version(ctx, TLS1_2_VERSION) != 1) goto done;
    SSL_CTX_set_options(ctx, SSL_OP_NO_COMPRESSION);
    if (tls_load_identity(ctx, cert, key) != 0) goto done;
    SSL_CTX_set_verify(ctx, SSL_VERIFY_PEER | SSL_VERIFY_FAIL_IF_NO_PEER_CERT, always_ok);
    ssl = SSL_new(ctx);
    if (!ssl) goto done;
    SSL_set_fd(ssl, fd);
    if (SSL_accept(ssl) != 1) goto done;
    X509 *peer = SSL_get1_peer_certificate(ssl);
    if (!peer) goto done;
    fp_hex(peer, (char *)peer_fp);
    X509_free(peer);
    sg_conn *c = calloc(1, sizeof(*c));
    if (!c) goto done;
    c->ssl = ssl;
    c->fd = fd;
    ssl = NULL;
    out = (uint64_t)(uintptr_t)c;
done:
    if (ssl) SSL_free(ssl);
    SSL_CTX_free(ctx);
    if (out == 0) { ERR_clear_error(); close(fd); }
    return out;
}

/* Connect TLS over fd. If expect_fp is non-empty, the peer fingerprint must match it.
 * Returns opaque handle, or 0 on failure (fd closed on failure). */
uint64_t sg_tls_connect(int fd, const uint8_t *cert_b, size_t cert_len, const uint8_t *key_b, size_t key_len,
                        const uint8_t *expect_fp, size_t expect_len, uint8_t *peer_fp) {
    char cert[512], key[512];
    tls_paths(cert_b, cert_len, key_b, key_len, cert, key, sizeof(cert));
    if (!cert[0] || !key[0]) return 0;
    SSL_CTX *ctx = SSL_CTX_new(TLS_client_method());
    if (!ctx) return 0;
    uint64_t out = 0;
    SSL *ssl = NULL;
    if (SSL_CTX_set_min_proto_version(ctx, TLS1_2_VERSION) != 1) goto done;
    SSL_CTX_set_options(ctx, SSL_OP_NO_COMPRESSION);
    if (tls_load_identity(ctx, cert, key) != 0) goto done;
    SSL_CTX_set_verify(ctx, SSL_VERIFY_PEER, always_ok);
    ssl = SSL_new(ctx);
    if (!ssl) goto done;
    SSL_set_fd(ssl, fd);
    if (SSL_connect(ssl) != 1) goto done;
    X509 *peer = SSL_get1_peer_certificate(ssl);
    if (!peer) goto done;
    fp_hex(peer, (char *)peer_fp);
    X509_free(peer);
    if (expect_len > 0) {
        char expect[80];
        if (copy_cstr(expect_fp, expect_len, expect, sizeof(expect)) != 0) goto done;
        if (expect[0] != '\0' && strcmp(expect, (const char *)peer_fp) != 0) goto done;
    }
    sg_conn *c = calloc(1, sizeof(*c));
    if (!c) goto done;
    c->ssl = ssl;
    c->fd = fd;
    ssl = NULL;
    out = (uint64_t)(uintptr_t)c;
done:
    if (ssl) SSL_free(ssl);
    SSL_CTX_free(ctx);
    if (out == 0) { ERR_clear_error(); close(fd); }
    return out;
}

int sg_tls_send(uint64_t handle, const uint8_t *buf, size_t len) {
    sg_conn *c = (sg_conn *)(uintptr_t)handle;
    if (!c || !c->ssl) return -1;
    uint64_t deadline = mono_ms() + SG_IO_TIMEOUT_MS;
    size_t off = 0;
    while (off < len) {
        int n = SSL_write(c->ssl, buf + off, (int)(len - off));
        if (n > 0) { off += (size_t)n; continue; }
        int e = SSL_get_error(c->ssl, n);
        if (e == SSL_ERROR_WANT_WRITE || e == SSL_ERROR_WANT_READ) {
            int left = (int)(deadline - mono_ms());
            if (left <= 0) return -1;
            struct pollfd p = { .fd = c->fd, .events = (short)(e == SSL_ERROR_WANT_READ ? POLLIN : POLLOUT), .revents = 0 };
            if (poll(&p, 1, left) <= 0 && mono_ms() >= deadline) return -1;
            continue;
        }
        if (e == SSL_ERROR_ZERO_RETURN) return -1;
        return -1;
    }
    return 0;
}

/* >0 bytes read, 0 peer closed, -1 error, -2 timeout. */
int sg_tls_recv(uint64_t handle, uint8_t *buf, size_t cap, int timeout_ms) {
    sg_conn *c = (sg_conn *)(uintptr_t)handle;
    if (!c || !c->ssl || cap == 0) return -1;
    uint64_t deadline = mono_ms() + (uint64_t)(timeout_ms < 0 ? 0 : timeout_ms);
    if (SSL_pending(c->ssl) == 0) {
        for (;;) {
            int left = (int)(deadline - mono_ms());
            if (left <= 0) return -2;
            struct pollfd p = { .fd = c->fd, .events = POLLIN, .revents = 0 };
            int pr = poll(&p, 1, left);
            if (pr == 0) return -2;
            if (pr < 0) { if (errno == EINTR) continue; return -1; }
            break;
        }
    }
    for (;;) {
        int n = SSL_read(c->ssl, buf, (int)(cap > 1u << 20 ? 1u << 20 : cap));
        if (n > 0) return n;
        int e = SSL_get_error(c->ssl, n);
        if (e == SSL_ERROR_ZERO_RETURN) return 0;
        if (e == SSL_ERROR_WANT_READ || e == SSL_ERROR_WANT_WRITE) {
            int left = (int)(deadline - mono_ms());
            if (left <= 0) return -2;
            struct pollfd p = { .fd = c->fd, .events = (short)(e == SSL_ERROR_WANT_READ ? POLLIN : POLLOUT), .revents = 0 };
            if (poll(&p, 1, left) <= 0) return -2;
            continue;
        }
        if (e == SSL_ERROR_SYSCALL && (errno == EAGAIN || errno == EWOULDBLOCK)) return -2;
        return -1;
    }
}

void sg_tls_close(uint64_t handle) {
    sg_conn *c = (sg_conn *)(uintptr_t)handle;
    if (!c) return;
    if (c->ssl) {
        /* Best-effort close_notify with a short bound so close never stalls the daemon loop. */
        if (c->fd >= 0) {
            struct timeval tv;
            tv.tv_sec = 0;
            tv.tv_usec = 100000;
            setsockopt(c->fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
            setsockopt(c->fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));
        }
        SSL_shutdown(c->ssl);
        SSL_free(c->ssl);
    }
    if (c->fd >= 0) close(c->fd);
    free(c);
}

/* ---------- UDP ---------- */

int sg_udp_open(uint16_t port) {
    int fd = socket(AF_INET, SOCK_DGRAM, 0);
    if (fd < 0) return -1;
    int one = 1;
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
#ifdef SO_REUSEPORT
    setsockopt(fd, SOL_SOCKET, SO_REUSEPORT, &one, sizeof(one));
#endif
    setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &one, sizeof(one));
    struct sockaddr_in sa;
    memset(&sa, 0, sizeof(sa));
    sa.sin_family = AF_INET;
    sa.sin_port = htons(port);
    sa.sin_addr.s_addr = htonl(INADDR_ANY);
    if (bind(fd, (struct sockaddr *)&sa, sizeof(sa)) != 0) { close(fd); return -1; }
    return fd;
}

int sg_udp_send(int fd, const uint8_t *ip, size_t ip_len, uint16_t port, const uint8_t *buf, size_t len) {
    struct sockaddr_in sa;
    if (fill_addr(ip, ip_len, port, &sa) != 0) return -1;
    ssize_t r = sendto(fd, buf, len, 0, (struct sockaddr *)&sa, sizeof(sa));
    return r == (ssize_t)len ? 0 : -1;
}

/* Sends one datagram to the subnet broadcast and one to loopback (for same-host setups). */
int sg_udp_broadcast(int fd, uint16_t port, const uint8_t *buf, size_t len) {
    struct sockaddr_in sa;
    memset(&sa, 0, sizeof(sa));
    sa.sin_family = AF_INET;
    sa.sin_port = htons(port);
    sa.sin_addr.s_addr = htonl(INADDR_BROADCAST);
    int ok = sendto(fd, buf, len, 0, (struct sockaddr *)&sa, sizeof(sa)) >= 0 ? 0 : -1;
    inet_pton(AF_INET, "127.0.0.1", &sa.sin_addr);
    if (sendto(fd, buf, len, 0, (struct sockaddr *)&sa, sizeof(sa)) >= 0) ok = 0;
    return ok;
}

/* Returns payload length, -2 timeout, -1 error. src_ip gets 16 bytes of dotted text. */
int sg_udp_recv(int fd, uint8_t *buf, size_t cap, uint8_t *src_ip, int timeout_ms) {
    struct pollfd p = { .fd = fd, .events = POLLIN, .revents = 0 };
    int pr = poll(&p, 1, timeout_ms);
    if (pr == 0) return -2;
    if (pr < 0) return errno == EINTR ? -2 : -1;
    struct sockaddr_in sa;
    socklen_t slen = sizeof(sa);
    ssize_t r = recvfrom(fd, buf, cap, 0, (struct sockaddr *)&sa, &slen);
    if (r < 0) return -1;
    if (src_ip) {
        char tmp[INET_ADDRSTRLEN];
        if (inet_ntop(AF_INET, &sa.sin_addr, tmp, sizeof(tmp))) {
            memset(src_ip, 0, 16);
            strncpy((char *)src_ip, tmp, 15);
        }
    }
    return (int)r;
}

/* ---------- Unix control socket and raw fd helpers ---------- */

int sg_unix_listen(const uint8_t *path_b, size_t len) {
    char path[108];
    if (len == 0 || copy_cstr(path_b, len, path, sizeof(path)) != 0) return -1;
    unlink(path);
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) return -1;
    struct sockaddr_un sa;
    memset(&sa, 0, sizeof(sa));
    sa.sun_family = AF_UNIX;
    strncpy(sa.sun_path, path, sizeof(sa.sun_path) - 1);
    if (bind(fd, (struct sockaddr *)&sa, sizeof(sa)) != 0 || listen(fd, 8) != 0) { close(fd); return -1; }
    chmod(path, 0600);
    return fd;
}

int sg_unix_connect(const uint8_t *path_b, size_t len, int timeout_ms) {
    char path[108];
    if (len == 0 || copy_cstr(path_b, len, path, sizeof(path)) != 0) return -1;
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) return -1;
    struct sockaddr_un sa;
    memset(&sa, 0, sizeof(sa));
    sa.sun_family = AF_UNIX;
    strncpy(sa.sun_path, path, sizeof(sa.sun_path) - 1);
    int flags = fcntl(fd, F_GETFL, 0);
    fcntl(fd, F_SETFL, flags | O_NONBLOCK);
    int r = connect(fd, (struct sockaddr *)&sa, sizeof(sa));
    if (r != 0 && errno != EINPROGRESS) { close(fd); return -1; }
    if (r != 0) {
        struct pollfd p = { .fd = fd, .events = POLLOUT, .revents = 0 };
        if (poll(&p, 1, timeout_ms) <= 0) { close(fd); return -1; }
        int err = 0;
        socklen_t elen = sizeof(err);
        if (getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &elen) != 0 || err != 0) { close(fd); return -1; }
    }
    fcntl(fd, F_SETFL, flags);
    return fd;
}

/* >0 bytes, 0 EOF, -2 timeout, -1 error. */
int sg_fd_read(int fd, uint8_t *buf, size_t cap, int timeout_ms) {
    struct pollfd p = { .fd = fd, .events = POLLIN, .revents = 0 };
    int pr = poll(&p, 1, timeout_ms);
    if (pr == 0) return -2;
    if (pr < 0) return errno == EINTR ? -2 : -1;
    ssize_t r = read(fd, buf, cap);
    if (r < 0) return (errno == EAGAIN || errno == EWOULDBLOCK) ? -2 : -1;
    return (int)r;
}

int sg_fd_write(int fd, const uint8_t *buf, size_t len) {
    return write_all_fd(fd, buf, len);
}

void sg_fd_close(int fd) {
    if (fd >= 0) close(fd);
}

/* Writes the peer's dotted IPv4 text into buf (at least 16 bytes). 0 ok, -1 error. */
int sg_peer_ip(int fd, uint8_t *buf) {
    struct sockaddr_in sa;
    socklen_t len = sizeof(sa);
    if (getpeername(fd, (struct sockaddr *)&sa, &len) != 0) return -1;
    if (sa.sin_family != AF_INET) return -1;
    char tmp[INET_ADDRSTRLEN];
    if (!inet_ntop(AF_INET, &sa.sin_addr, tmp, sizeof(tmp))) return -1;
    memset(buf, 0, 16);
    strncpy((char *)buf, tmp, 15);
    return 0;
}
