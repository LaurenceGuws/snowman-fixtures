/* The real driver needs libwayland objects and these generated protocol declarations. */
#define _GNU_SOURCE
#define VK_USE_PLATFORM_WAYLAND_KHR
#include "layer-shell.h"
#include "presentation-time-client.h"
#include "xdg-shell.h"
#include <errno.h>
#include <poll.h>
#include <stdlib.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <sys/sysmacros.h>
#include <time.h>
#include <unistd.h>
#include <vulkan/vulkan.h>
#include <wayland-client.h>
