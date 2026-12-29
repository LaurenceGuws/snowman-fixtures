/* Test-only ABI for the independent libwayland lock admission probe. */
#define _GNU_SOURCE
#include "ext-session-lock-v1-client.h"
#include <errno.h>
#include <poll.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <wayland-client.h>
