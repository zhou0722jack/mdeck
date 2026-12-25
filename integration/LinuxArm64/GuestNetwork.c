// SPDX-License-Identifier: GPL-3.0-or-later
// Optional host adapter. Neither Linux socket numbers nor guest pointers are
// passed to host socket APIs. Listeners remain IPv4 loopback only.
#if !defined(_WIN32) && !defined(__APPLE__) && !defined(_POSIX_C_SOURCE)
#define _POSIX_C_SOURCE 200809L
#endif
#include "GuestNetwork.h"
#include <stdlib.h>
#include <string.h>
#ifdef _WIN32
#include <winsock2.h>
#include <ws2tcpip.h>
#pragma comment(lib, "ws2_32.lib")
typedef SOCKET Handle;
typedef int AddressLen;
typedef WSAPOLLFD PollFD;
#define NET_ERR(e) WSA##e
#define NET_CLOSE closesocket
#define NET_POLL WSAPoll
#define NET_BAD INVALID_SOCKET
#else
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <netdb.h>
#include <poll.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <unistd.h>
typedef int Handle;
typedef socklen_t AddressLen;
typedef struct pollfd PollFD;
#define NET_ERR(e) e
#define NET_CLOSE close
#define NET_POLL poll
#define NET_BAD (-1)
#endif

typedef struct sockaddr_in IPv4;
struct NGNetwork {
    Handle fd;
    bool udp, dns, bound;
    uint8_t reply[512];
    unsigned reply_len;
};

void ng_net_enable_loopback(NGGuest *g) {
    if (g) g->allow_loopback = true;
}

void ng_net_enable_internet(NGGuest *g) {
    if (g) g->allow_internet = g->allow_loopback = true;
}

static int linux_error(int e) {
    switch (e) {
    case 0: return 0;
    case NET_ERR(EWOULDBLOCK): return -11;
    case NET_ERR(EACCES): return -13;
    case NET_ERR(EINVAL): return -22;
    case NET_ERR(EMFILE): return -24;
    case NET_ERR(ENOTSOCK): return -88;
    case NET_ERR(EDESTADDRREQ): return -89;
    case NET_ERR(EMSGSIZE): return -90;
    case NET_ERR(EOPNOTSUPP): return -95;
    case NET_ERR(EADDRINUSE): return -98;
    case NET_ERR(EADDRNOTAVAIL): return -99;
    case NET_ERR(ECONNABORTED): return -103;
    case NET_ERR(ECONNRESET): return -104;
    case NET_ERR(ENOBUFS): return -105;
    case NET_ERR(EISCONN): return -106;
    case NET_ERR(ENOTCONN): return -107;
    case NET_ERR(ETIMEDOUT): return -110;
    case NET_ERR(ECONNREFUSED): return -111;
    case NET_ERR(EALREADY): return -114;
    case NET_ERR(EINPROGRESS): return -115;
#ifdef _WIN32
    case WSAESHUTDOWN: return -32;
#else
    case EPIPE: return -32;
#endif
    default: return -5;
    }
}

static int failure(void) {
#ifdef _WIN32
    return linux_error(WSAGetLastError());
#else
    return linux_error(errno);
#endif
}

void ng_net_close(NGNetwork *net) {
    if (!net) return;
    if (net->fd != NET_BAD) NET_CLOSE(net->fd);
#ifdef _WIN32
    WSACleanup();
#endif
    free(net);
}

static NGNetwork *allocate_net(bool udp) {
    NGNetwork *net = calloc(1, sizeof *net);
    if (!net) return NULL;
#ifdef _WIN32
    WSADATA wsa;
    if (WSAStartup(MAKEWORD(2, 2), &wsa)) {
        free(net);
        return NULL;
    }
#endif
    net->fd = NET_BAD;
    net->udp = udp;
    return net;
}

static int finish_socket(NGNetwork *net, NGNetwork **out) {
    bool ok = net->fd != NET_BAD;
#ifdef _WIN32
    u_long enabled = 1;
    if (ok) ok = ioctlsocket(net->fd, FIONBIO, &enabled) == 0;
#else
    if (ok) ok = fcntl(net->fd, F_SETFD, FD_CLOEXEC) == 0 &&
                 fcntl(net->fd, F_SETFL, O_NONBLOCK) == 0;
#ifdef SO_NOSIGPIPE
    int enabled = 1;
    if (ok) ok = setsockopt(net->fd, SOL_SOCKET, SO_NOSIGPIPE, &enabled, sizeof enabled) == 0;
#endif
#endif
    if (!ok) {
        int rc = failure();
        ng_net_close(net);
        return rc;
    }
    *out = net;
    return 0;
}

int ng_net_socket(unsigned type, unsigned protocol, NGNetwork **out) {
    if (type != 1 && type != 2) return -94;
    if (protocol && protocol != (type == 1 ? 6u : 17u)) return -93;
    NGNetwork *net = allocate_net(type == 2);
    if (!net) return -12;
    net->fd = socket(AF_INET, net->udp ? SOCK_DGRAM : SOCK_STREAM, 0);
    return finish_socket(net, out);
}

static int address_in(NGGuest *g, uint64_t addr, uint32_t len, IPv4 *sa) {
    uint8_t raw[16];
    if (len < sizeof raw) return -22;
    if (!ng_read(g, addr, raw, sizeof raw, NG_R)) return -14;
    if (raw[0] != 2 || raw[1]) return -97;
    if (!g->allow_internet && (raw[4] != 127 || raw[5] || raw[6] || (raw[7] != 1 && raw[7] != 53)))
        return -13;
    *sa = (IPv4){.sin_family = AF_INET};
#ifdef __APPLE__
    sa->sin_len = sizeof *sa;
#endif
    memcpy(&sa->sin_port, raw + 2, 2);
    memcpy(&sa->sin_addr, raw + 4, 4);
    return 0;
}

static int address_out(NGGuest *g, uint64_t addr, uint64_t size, const IPv4 *sa) {
    uint32_t len, full = 16;
    if (!ng_read(g, size, &len, sizeof len, NG_R) || !ng_accessible(g, size, sizeof len, NG_W))
        return -14;
    if (len > INT32_MAX) return -22;
    if (len > full) len = full;
    if (!ng_accessible(g, addr, len, NG_W)) return -14;
    if (!sa) return 0;
    uint8_t raw[16] = {2};
    memcpy(raw + 2, &sa->sin_port, 2);
    memcpy(raw + 4, &sa->sin_addr, 4);
    return ng_write(g, addr, raw, len) && ng_write(g, size, &full, sizeof full) ? 0 : -14;
}

int ng_net_accept(NGGuest *g, NGNetwork *net, NGNetwork **out) {
    if (net->udp) return -95;
    if (g->x[1] && address_out(g, g->x[1], g->x[2], NULL)) return -14;
    NGNetwork *peer = allocate_net(false);
    if (!peer) return -12;
    IPv4 addr;
    AddressLen size = sizeof addr;
    peer->fd = accept(net->fd, (struct sockaddr *)&addr, &size);
    int rc = finish_socket(peer, out);
    if (rc) return rc;
    if ((ntohl(addr.sin_addr.s_addr) >> 24) != 127 ||
        (g->x[1] && address_out(g, g->x[1], g->x[2], &addr))) {
        ng_net_close(peer);
        *out = NULL;
        return -103;
    }
    return 0;
}

unsigned ng_net_ready(NGNetwork *net) {
    PollFD p = {.fd = net->fd, .events = POLLIN | POLLOUT};
    if (NET_POLL(&p, 1, 0) < 0) return 8;
    return ((net->reply_len || (p.revents & POLLIN)) ? 1u : 0u) |
           ((p.revents & POLLOUT) ? 4u : 0u) | ((p.revents & POLLERR) ? 8u : 0u) |
           ((p.revents & POLLHUP) ? 16u : 0u);
}

bool ng_net_pause(NGNetwork *net, unsigned events) {
    short mask = 0;
    if (events & (1 | 64 | 8192)) mask |= POLLIN;
    if (events & (4 | 256)) mask |= POLLOUT;
    PollFD p = {.fd = net->fd, .events = mask};
    if (net->reply_len && (mask & POLLIN)) return false;
    return NET_POLL(&p, 1, 1) <= 0;
}

static bool dns_address(const IPv4 *sa) {
    return sa->sin_addr.s_addr == htonl(0x7f000035u) && sa->sin_port == htons(53);
}

// A/AAAA questions to 127.0.0.53 are local. Only opt-in outbound sessions
// may pass a well-formed host name to the system resolver.
static int answer_dns(NGNetwork *net, const uint8_t *q, unsigned n, bool internet) {
    if (n < 17 || n > 480 || (q[2] & 0xf8) || q[4] || q[5] != 1) return -22;
    unsigned end = 12;
    while (end < n && q[end]) {
        if (q[end] > 63) return -22;
        end += 1u + q[end];
    }
    if (end + 5 > n || end > 266 || q[end + 3] || q[end + 4] != 1) return -22;
    bool local = end == 22 && q[12] == 9;
    for (unsigned i = 0; local && i < 9; ++i)
        local = (q[13 + i] | 32) == (unsigned)"localhost"[i];
    unsigned type = q[end + 1] * 256u + q[end + 2];
    unsigned len = type == 1 ? 4 : type == 28 ? 16 : 0;
    uint8_t ip[16] = {0};
    bool found = local;
    if (local && len) {
        if (len == 4) ip[0] = 127;
        ip[len - 1] = 1;
    } else if (internet && len && end > 12) {
        char host[256];
        unsigned used = 0;
        for (unsigned i = 12; i < end;) {
            if (used) host[used++] = '.';
            unsigned size = q[i++];
            while (size--) {
                unsigned c = q[i++];
                if (!((c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') ||
                      (c >= '0' && c <= '9') || c == '-' || c == '_')) return -22;
                host[used++] = (char)c;
            }
        }
        host[used] = 0;
        struct addrinfo hint = {0}, *result = NULL;
        hint.ai_family = type == 1 ? AF_INET : AF_INET6;
        if (!getaddrinfo(host, NULL, &hint, &result)) {
            if (result && result->ai_family == hint.ai_family && result->ai_addr) {
                if (type == 1) memcpy(ip, &((IPv4 *)result->ai_addr)->sin_addr, 4);
                else memcpy(ip, &((struct sockaddr_in6 *)result->ai_addr)->sin6_addr, 16);
                found = true;
            }
            if (result) freeaddrinfo(result);
        }
    }
    uint8_t *r = net->reply;
    memcpy(r, q, end + 5);
    r[2] = 0x84 | (q[2] & 1);
    r[3] = found ? 0 : 3;
    memset(r + 6, 0, 6);
    net->reply_len = end + 5;
    if (len && found) {
        r[7] = 1;
        uint8_t answer[28] = {0xc0, 12, 0, (uint8_t)type, 0, 1, 0, 0, 0, 60, 0, (uint8_t)len};
        memcpy(answer + 12, ip, len);
        memcpy(r + net->reply_len, answer, 12 + len);
        net->reply_len += 12 + len;
    }
    return (int)n;
}

static int get_error(NGNetwork *net) {
    int value = 0;
    AddressLen size = sizeof value;
    if (getsockopt(net->fd, SOL_SOCKET, SO_ERROR, (char *)&value, &size)) return failure();
    return linux_error(value);
}

static int bind_loopback(NGNetwork *net) {
    if (net->bound) return 0;
    IPv4 sa = {.sin_family = AF_INET};
#ifdef __APPLE__
    sa.sin_len = sizeof sa;
#endif
    sa.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    if (bind(net->fd, (struct sockaddr *)&sa, sizeof sa)) return failure();
    net->bound = true;
    return 0;
}

static int64_t net_transfer(NGGuest *g, NGNetwork *net, uint32_t nr, bool nonblock) {
    const uint64_t *x = g->x;
    bool writing = nr == 64 || nr == 206;
    unsigned flags = nr == 206 || nr == 207 ? (unsigned)x[3] : 0;
    if (flags & ~(0x40u | (writing ? 0x4000u : 2u))) return -95;
    if (writing && net->udp && x[2] > 65507) return -90;
    int len = x[2] > 65535 ? 65535 : (int)x[2];
    if (!ng_accessible(g, x[1], len, writing ? NG_R : NG_W)) return -14;
    bool named = (nr == 206 || nr == 207) && x[4];
    IPv4 addr = {0};
    AddressLen size = sizeof addr;
    if (named) {
        int rc = writing ? address_in(g, x[4], (uint32_t)x[5], &addr) :
                           address_out(g, x[4], x[5], NULL);
        if (rc) return rc;
        if (writing && !net->udp) return -106;
    }
    char *buf = malloc(!writing && net->udp ? 65535 : len + 1);
    if (!buf) return -12;
    int rc;
    if (writing) {
        int host_flags = 0;
#ifdef MSG_NOSIGNAL
        host_flags = MSG_NOSIGNAL;
#endif
        if (!ng_read(g, x[1], buf, len, NG_R)) rc = -14;
        else if (net->udp && (named ? dns_address(&addr) : net->dns))
            rc = answer_dns(net, (const uint8_t *)buf, len, g->allow_internet);
        else {
            if (net->udp && !g->allow_internet && (rc = bind_loopback(net)) < 0) {
                free(buf);
                return rc;
            }
            rc = named ? (int)sendto(net->fd, buf, len, host_flags, (struct sockaddr *)&addr, size)
                       : (int)send(net->fd, buf, len, host_flags);
            if (rc < 0) rc = failure();
        }
    } else {
        if (net->reply_len) {
            addr.sin_addr.s_addr = htonl(0x7f000035u);
            addr.sin_port = htons(53);
            rc = (int)net->reply_len;
            memcpy(buf, net->reply, rc);
            if (!(flags & 2)) net->reply_len = 0;
        } else {
            rc = (int)recvfrom(net->fd, buf, net->udp ? 65535 : len, (flags & 2) ? MSG_PEEK : 0,
                              (struct sockaddr *)&addr, &size);
            if (rc < 0) rc = failure();
        }
        if (rc > len) rc = len;
        if (rc >= 0 && (!ng_write(g, x[1], buf, rc) ||
                        (named && address_out(g, x[4], x[5], &addr)))) rc = -14;
    }
    free(buf);
    return rc == -11 && !nonblock && !(flags & 0x40) ? NG_RETRY : rc;
}

int64_t ng_net_syscall(NGGuest *g, NGNetwork *net, uint32_t nr, bool nonblock) {
    const uint64_t *x = g->x;
    IPv4 addr = {0};
    AddressLen size = sizeof addr;
    switch (nr) {
    case 29: {
        if (x[1] != 0x541b) return -25;
#ifdef _WIN32
        u_long bytes = 0;
        if (ioctlsocket(net->fd, FIONREAD, &bytes)) return failure();
#else
        int bytes = 0;
        if (ioctl(net->fd, FIONREAD, &bytes)) return failure();
#endif
        uint32_t result = net->reply_len ? net->reply_len : (uint32_t)bytes;
        return ng_write(g, x[2], &result, 4) ? 0 : -14;
    }
    case 63: case 64: case 206: case 207: return net_transfer(g, net, nr, nonblock);
    case 67: return -29;
    case 200: case 203: {
        int rc = address_in(g, x[1], (uint32_t)x[2], &addr);
        if (rc) return rc;
        if (nr == 200) {
            if (addr.sin_addr.s_addr != htonl(INADDR_LOOPBACK)) return -13;
            if (bind(net->fd, (struct sockaddr *)&addr, size)) return failure();
            net->bound = true;
            return 0;
        }
        net->dns = net->udp && dns_address(&addr);
        if (net->dns) return 0;
        if (!g->allow_internet && (rc = bind_loopback(net)) < 0) return rc;
        if (!connect(net->fd, (struct sockaddr *)&addr, size)) return 0;
        rc = failure();
        if (rc != -11 && rc != -115) return rc;
        if (nonblock) return -115;
        PollFD p = {.fd = net->fd, .events = POLLOUT};
        if (NET_POLL(&p, 1, 25) <= 0) return -115;
        return get_error(net);
    }
    case 201: {
        if (net->udp) return -95;
        int rc = bind_loopback(net);
        if (rc) return rc;
        return listen(net->fd, (int)x[1]) ? failure() : 0;
    }
    case 204: case 205:
        if (nr == 205 && net->dns) {
            addr.sin_addr.s_addr = htonl(0x7f000035u);
            addr.sin_port = htons(53);
        } else if (nr == 204 ? getsockname(net->fd, (struct sockaddr *)&addr, &size)
                            : getpeername(net->fd, (struct sockaddr *)&addr, &size)) return failure();
        return address_out(g, x[1], x[2], &addr);
    case 209: {
        if (x[1] != 1 || (x[2] != 3 && x[2] != 4)) return -92;
        uint32_t len;
        if (!ng_read(g, x[4], &len, 4, NG_R) || !ng_accessible(g, x[4], 4, NG_W)) return -14;
        if (len > 4) len = 4;
        if (!ng_accessible(g, x[3], len, NG_W)) return -14;
        int value = x[2] == 3 ? (net->udp ? 2 : 1) : -get_error(net);
        return ng_write(g, x[3], &value, len) && ng_write(g, x[4], &len, 4) ? 0 : -14;
    }
    case 210:
        if (x[1] > 2) return -22;
        return shutdown(net->fd, (int)x[1]) ? failure() : 0;
    default: return -95;
    }
}
