// SPDX-License-Identifier: GPL-3.0-or-later
#ifndef MDECK_GUEST_NETWORK_H
#define MDECK_GUEST_NETWORK_H
#include "NGInternal.h"

typedef struct NGNetwork NGNetwork;

// Off by default. Only explicitly enabled sessions can create loopback sockets.
void ng_net_enable_loopback(NGGuest *g);
// Also allow outgoing IPv4 connections and host DNS for trusted workloads.
void ng_net_enable_internet(NGGuest *g);
void ng_net_close(NGNetwork *net);
unsigned ng_net_ready(NGNetwork *net);
bool ng_net_pause(NGNetwork *net, unsigned events);
int ng_net_socket(unsigned type, unsigned protocol, NGNetwork **out);
int ng_net_accept(NGGuest *g, NGNetwork *net, NGNetwork **out);
int64_t ng_net_syscall(NGGuest *g, NGNetwork *net, uint32_t nr, bool nonblock);
#endif
