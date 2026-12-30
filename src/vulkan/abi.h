/* Genuine Vulkan, libwayland-client and private fixture POSIX declarations. */
#define _GNU_SOURCE
#define VK_USE_PLATFORM_WAYLAND_KHR
#include "layer-shell.h"
#include "presentation-time-client.h"
#include "xdg-shell.h"
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <stdlib.h>
#include <sys/mman.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/sysmacros.h>
#include <time.h>
#include <unistd.h>
#include <vulkan/vulkan.h>
#include <wayland-client.h>
