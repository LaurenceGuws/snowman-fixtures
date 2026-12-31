//! Independent Vulkan producer; no product renderer or Wayland server owner is linked.
const std = @import("std");
const c = @import("vulkan_abi");
const expect = std.testing.expect;
const equal = std.testing.expectEqual;
const ipc = @import("vulkan-image-protocol.zig");
const Request = ipc.Request;
const Metadata = ipc.Metadata;
const side = ipc.side;
const modifier_limit = ipc.modifier_limit;
const planes_limit = ipc.planes;
const dependency_fd = 3;

fn vk(result: c.VkResult) !void {
    try equal(c.VK_SUCCESS, result);
}

fn memoryType(gpu: c.VkPhysicalDevice, bits: u32, flags: c.VkMemoryPropertyFlags) !u32 {
    var properties: c.VkPhysicalDeviceMemoryProperties = undefined;
    c.vkGetPhysicalDeviceMemoryProperties(gpu, &properties);
    for (properties.memoryTypes[0..properties.memoryTypeCount], 0..) |kind, i| {
        if (bits & (@as(u32, 1) << @as(u5, @intCast(i))) != 0 and kind.propertyFlags & flags == flags) return @intCast(i);
    }
    return error.MemoryTypeUnavailable;
}

fn chooseGpu(instance: c.VkInstance, fd: c_int, out: *std.Io.Writer) !c.VkPhysicalDevice {
    var devices: [16]c.VkPhysicalDevice = undefined;
    var chosen: c.VkPhysicalDevice = null;
    var count: u32 = devices.len;
    try vk(c.vkEnumeratePhysicalDevices(instance, &count, &devices));
    var st: c.struct_stat = undefined;
    try expect(c.fstat(fd, &st) == 0 and st.st_mode & c.S_IFMT == c.S_IFCHR);
    const major = c.gnu_dev_major(st.st_rdev);
    const minor = c.gnu_dev_minor(st.st_rdev);
    for (devices[0..count]) |device| {
        var drm: c.VkPhysicalDeviceDrmPropertiesEXT = .{ .sType = c.VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_DRM_PROPERTIES_EXT };
        var props: c.VkPhysicalDeviceProperties2 = .{ .sType = c.VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_PROPERTIES_2, .pNext = &drm };
        c.vkGetPhysicalDeviceProperties2(device, &props);
        if (drm.hasRender != 0 and drm.renderMajor == major and drm.renderMinor == minor) {
            try expect(chosen == null);
            chosen = device;
            try out.print("vulkan_device={s} drm={d}:{d} driver={d}\n", .{ std.mem.sliceTo(&props.properties.deviceName, 0), major, minor, props.properties.driverVersion });
        }
    }
    return chosen orelse error.RenderNodeUnavailable;
}

fn chooseModifier(gpu: c.VkPhysicalDevice, mods: []const u64, linear: bool, pixel: c.VkFormat, width: u32, height: u32) !c.VkDrmFormatModifierPropertiesEXT {
    var list: c.VkDrmFormatModifierPropertiesListEXT = .{ .sType = c.VK_STRUCTURE_TYPE_DRM_FORMAT_MODIFIER_PROPERTIES_LIST_EXT };
    var props: c.VkFormatProperties2 = .{ .sType = c.VK_STRUCTURE_TYPE_FORMAT_PROPERTIES_2, .pNext = &list };
    c.vkGetPhysicalDeviceFormatProperties2(gpu, pixel, &props);
    var available: [256]c.VkDrmFormatModifierPropertiesEXT = undefined;
    try expect(list.drmFormatModifierCount > 0 and list.drmFormatModifierCount <= available.len);
    list.pDrmFormatModifierProperties = &available;
    c.vkGetPhysicalDeviceFormatProperties2(gpu, pixel, &props);
    for (mods) |mod| {
        if ((mod == 0) != linear) continue;
        for (available[0..list.drmFormatModifierCount]) |p| {
            if (p.drmFormatModifier != mod or p.drmFormatModifierTilingFeatures & c.VK_FORMAT_FEATURE_TRANSFER_DST_BIT == 0) continue;
            const modifier: c.VkPhysicalDeviceImageDrmFormatModifierInfoEXT = .{ .sType = c.VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_IMAGE_DRM_FORMAT_MODIFIER_INFO_EXT, .drmFormatModifier = mod, .sharingMode = c.VK_SHARING_MODE_EXCLUSIVE };
            const external: c.VkPhysicalDeviceExternalImageFormatInfo = .{ .sType = c.VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_EXTERNAL_IMAGE_FORMAT_INFO, .pNext = &modifier, .handleType = c.VK_EXTERNAL_MEMORY_HANDLE_TYPE_DMA_BUF_BIT_EXT };
            const request: c.VkPhysicalDeviceImageFormatInfo2 = .{ .sType = c.VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_IMAGE_FORMAT_INFO_2, .pNext = &external, .format = pixel, .type = c.VK_IMAGE_TYPE_2D, .tiling = c.VK_IMAGE_TILING_DRM_FORMAT_MODIFIER_EXT, .usage = c.VK_IMAGE_USAGE_TRANSFER_DST_BIT };
            var exported: c.VkExternalImageFormatProperties = .{ .sType = c.VK_STRUCTURE_TYPE_EXTERNAL_IMAGE_FORMAT_PROPERTIES };
            var result: c.VkImageFormatProperties2 = .{ .sType = c.VK_STRUCTURE_TYPE_IMAGE_FORMAT_PROPERTIES_2, .pNext = &exported };
            const rc = c.vkGetPhysicalDeviceImageFormatProperties2(gpu, &request, &result);
            if (rc == c.VK_ERROR_FORMAT_NOT_SUPPORTED) continue;
            try vk(rc);
            const e = exported.externalMemoryProperties;
            if (result.imageFormatProperties.maxExtent.width < width or result.imageFormatProperties.maxExtent.height < height or e.externalMemoryFeatures & c.VK_EXTERNAL_MEMORY_FEATURE_EXPORTABLE_BIT == 0 or e.compatibleHandleTypes & c.VK_EXTERNAL_MEMORY_HANDLE_TYPE_DMA_BUF_BIT_EXT == 0) continue;
            try expect(p.drmFormatModifierPlaneCount > 0 and p.drmFormatModifierPlaneCount <= planes_limit);
            return p;
        }
    }
    std.debug.print("No exportable Vulkan modifier in advertised {s} set ({d} entries)\n", .{ if (linear) "linear" else "nonlinear", mods.len });
    return error.ExportableModifierUnavailable;
}

const Image = struct {
    instance: c.VkInstance = null,
    device: c.VkDevice = null,
    image: c.VkImage = null,
    memory: c.VkDeviceMemory = null,
    queue: c.VkQueue = null,
    pool: c.VkCommandPool = null,
    staging: c.VkBuffer = null,
    stage_memory: c.VkDeviceMemory = null,
    gate: c.VkSemaphore = null,
    completion: c.VkSemaphore = null,
    fd: c_int = -1,
    fence: c_int = -1,
    meta: Metadata = .{},

    fn exportImage(image: *Image, render_fd: c_int, request: *const Request, width: u32, height: u32, out: *std.Io.Writer) !void {
        const pending = request.pending != 0;
        const app: c.VkApplicationInfo = .{ .sType = c.VK_STRUCTURE_TYPE_APPLICATION_INFO, .pApplicationName = "snowman-image-lab", .apiVersion = c.VK_API_VERSION_1_2 };
        try vk(c.vkCreateInstance(&.{ .sType = c.VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO, .pApplicationInfo = &app }, null, &image.instance));
        const gpu = try chooseGpu(image.instance, render_fd, out);
        const pixel: c.VkFormat = if (request.matrix_format == 0x34324241) c.VK_FORMAT_R8G8B8A8_UNORM else c.VK_FORMAT_B8G8R8A8_UNORM;
        const chosen = try chooseModifier(gpu, request.modifiers[0..request.count], request.linear != 0, pixel, width, height);
        image.meta.modifier = chosen.drmFormatModifier;
        image.meta.planes = chosen.drmFormatModifierPlaneCount;
        var count: u32 = 0;
        c.vkGetPhysicalDeviceQueueFamilyProperties(gpu, &count, null);
        var families: [32]c.VkQueueFamilyProperties = undefined;
        try expect(count > 0 and count <= families.len);
        c.vkGetPhysicalDeviceQueueFamilyProperties(gpu, &count, &families);
        const family: u32 = for (families[0..count], 0..) |f, i| {
            if (f.queueCount != 0 and f.queueFlags & c.VK_QUEUE_GRAPHICS_BIT != 0) break @intCast(i);
        } else return error.GraphicsQueueUnavailable;
        const priority: f32 = 0;
        const queue_info: c.VkDeviceQueueCreateInfo = .{ .sType = c.VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO, .queueFamilyIndex = family, .queueCount = 1, .pQueuePriorities = &priority };
        const extensions = [_][*c]const u8{
            c.VK_KHR_EXTERNAL_MEMORY_FD_EXTENSION_NAME,        c.VK_EXT_EXTERNAL_MEMORY_DMA_BUF_EXTENSION_NAME,
            c.VK_EXT_IMAGE_DRM_FORMAT_MODIFIER_EXTENSION_NAME, c.VK_EXT_QUEUE_FAMILY_FOREIGN_EXTENSION_NAME,
            c.VK_KHR_EXTERNAL_SEMAPHORE_FD_EXTENSION_NAME,
        };
        if (pending) {
            var props: c.VkExternalSemaphoreProperties = .{ .sType = c.VK_STRUCTURE_TYPE_EXTERNAL_SEMAPHORE_PROPERTIES };
            c.vkGetPhysicalDeviceExternalSemaphoreProperties(gpu, &.{ .sType = c.VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_EXTERNAL_SEMAPHORE_INFO, .handleType = c.VK_EXTERNAL_SEMAPHORE_HANDLE_TYPE_SYNC_FD_BIT }, &props);
            const required = c.VK_EXTERNAL_SEMAPHORE_FEATURE_EXPORTABLE_BIT | c.VK_EXTERNAL_SEMAPHORE_FEATURE_IMPORTABLE_BIT;
            try expect(props.externalSemaphoreFeatures & required == required);
        }
        try vk(c.vkCreateDevice(gpu, &.{ .sType = c.VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO, .queueCreateInfoCount = 1, .pQueueCreateInfos = &queue_info, .enabledExtensionCount = if (pending) 5 else 4, .ppEnabledExtensionNames = &extensions }, null, &image.device));
        const device = image.device;
        c.vkGetDeviceQueue(device, family, 0, &image.queue);
        const modifier: c.VkImageDrmFormatModifierListCreateInfoEXT = .{ .sType = c.VK_STRUCTURE_TYPE_IMAGE_DRM_FORMAT_MODIFIER_LIST_CREATE_INFO_EXT, .drmFormatModifierCount = 1, .pDrmFormatModifiers = &image.meta.modifier };
        const external: c.VkExternalMemoryImageCreateInfo = .{ .sType = c.VK_STRUCTURE_TYPE_EXTERNAL_MEMORY_IMAGE_CREATE_INFO, .pNext = &modifier, .handleTypes = c.VK_EXTERNAL_MEMORY_HANDLE_TYPE_DMA_BUF_BIT_EXT };
        try vk(c.vkCreateImage(device, &.{ .sType = c.VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO, .pNext = &external, .imageType = c.VK_IMAGE_TYPE_2D, .format = pixel, .extent = .{ .width = width, .height = height, .depth = 1 }, .mipLevels = 1, .arrayLayers = 1, .samples = c.VK_SAMPLE_COUNT_1_BIT, .tiling = c.VK_IMAGE_TILING_DRM_FORMAT_MODIFIER_EXT, .usage = c.VK_IMAGE_USAGE_TRANSFER_DST_BIT, .sharingMode = c.VK_SHARING_MODE_EXCLUSIVE, .initialLayout = c.VK_IMAGE_LAYOUT_UNDEFINED }, null, &image.image));
        var requirements: c.VkMemoryRequirements = undefined;
        c.vkGetImageMemoryRequirements(device, image.image, &requirements);
        const dedicated: c.VkMemoryDedicatedAllocateInfo = .{ .sType = c.VK_STRUCTURE_TYPE_MEMORY_DEDICATED_ALLOCATE_INFO, .image = image.image };
        const exported: c.VkExportMemoryAllocateInfo = .{ .sType = c.VK_STRUCTURE_TYPE_EXPORT_MEMORY_ALLOCATE_INFO, .pNext = &dedicated, .handleTypes = c.VK_EXTERNAL_MEMORY_HANDLE_TYPE_DMA_BUF_BIT_EXT };
        try vk(c.vkAllocateMemory(device, &.{ .sType = c.VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO, .pNext = &exported, .allocationSize = requirements.size, .memoryTypeIndex = try memoryType(gpu, requirements.memoryTypeBits, 0) }, null, &image.memory));
        try vk(c.vkBindImageMemory(device, image.image, image.memory, 0));
        const pixels = @as(usize, width) * height;
        const bytes = pixels * @sizeOf(u32);
        try vk(c.vkCreateBuffer(device, &.{ .sType = c.VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO, .size = bytes, .usage = c.VK_BUFFER_USAGE_TRANSFER_SRC_BIT, .sharingMode = c.VK_SHARING_MODE_EXCLUSIVE }, null, &image.staging));
        c.vkGetBufferMemoryRequirements(device, image.staging, &requirements);
        try vk(c.vkAllocateMemory(device, &.{ .sType = c.VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO, .allocationSize = requirements.size, .memoryTypeIndex = try memoryType(gpu, requirements.memoryTypeBits, c.VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | c.VK_MEMORY_PROPERTY_HOST_COHERENT_BIT) }, null, &image.stage_memory));
        try vk(c.vkBindBufferMemory(device, image.staging, image.stage_memory, 0));
        // zig-audit: acknowledge anyopaque
        // reason: vkMapMemory supplies the actual Vulkan-mapped staging bytes.
        var mapped: ?*anyopaque = null;
        try vk(c.vkMapMemory(device, image.stage_memory, 0, bytes, 0, &mapped));
        // zig-audit: acknowledge ptr_cast
        // reason: The Vulkan allocation contains exactly this many 32-bit pixel words.
        // zig-audit: acknowledge align_cast
        // reason: Vulkan host-visible allocation is aligned for these pixel words.
        const words: [*]u32 = @ptrCast(@alignCast(mapped orelse return error.Mapping));
        if (request.matrix_format != 0) {
            for (words[0..pixels], 0..) |*word, i| word.* = ipc.matrixPixel(request.matrix_format, width, @intCast(i % width));
        } else @memcpy(words[0..pixels], request.pixels[0..pixels]);
        c.vkUnmapMemory(device, image.stage_memory);
        try vk(c.vkCreateCommandPool(device, &.{ .sType = c.VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO, .queueFamilyIndex = family }, null, &image.pool));
        var command: c.VkCommandBuffer = null;
        try vk(c.vkAllocateCommandBuffers(device, &.{ .sType = c.VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO, .commandPool = image.pool, .level = c.VK_COMMAND_BUFFER_LEVEL_PRIMARY, .commandBufferCount = 1 }, &command));
        try vk(c.vkBeginCommandBuffer(command, &.{ .sType = c.VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO, .flags = c.VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT }));
        var barrier: c.VkImageMemoryBarrier = .{ .sType = c.VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER, .dstAccessMask = c.VK_ACCESS_TRANSFER_WRITE_BIT, .oldLayout = c.VK_IMAGE_LAYOUT_UNDEFINED, .newLayout = c.VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, .srcQueueFamilyIndex = c.VK_QUEUE_FAMILY_IGNORED, .dstQueueFamilyIndex = c.VK_QUEUE_FAMILY_IGNORED, .image = image.image, .subresourceRange = .{ .aspectMask = c.VK_IMAGE_ASPECT_COLOR_BIT, .baseMipLevel = 0, .levelCount = 1, .baseArrayLayer = 0, .layerCount = 1 } };
        c.vkCmdPipelineBarrier(command, c.VK_PIPELINE_STAGE_TOP_OF_PIPE_BIT, c.VK_PIPELINE_STAGE_TRANSFER_BIT, 0, 0, null, 0, null, 1, &barrier);
        c.vkCmdCopyBufferToImage(command, image.staging, image.image, c.VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, 1, &.{ .imageSubresource = .{ .aspectMask = c.VK_IMAGE_ASPECT_COLOR_BIT, .mipLevel = 0, .baseArrayLayer = 0, .layerCount = 1 }, .imageExtent = .{ .width = width, .height = height, .depth = 1 } });
        barrier.srcAccessMask = c.VK_ACCESS_TRANSFER_WRITE_BIT;
        barrier.dstAccessMask = 0;
        barrier.oldLayout = c.VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL;
        barrier.newLayout = c.VK_IMAGE_LAYOUT_GENERAL;
        barrier.srcQueueFamilyIndex = family;
        barrier.dstQueueFamilyIndex = c.VK_QUEUE_FAMILY_FOREIGN_EXT;
        c.vkCmdPipelineBarrier(command, c.VK_PIPELINE_STAGE_TRANSFER_BIT, c.VK_PIPELINE_STAGE_BOTTOM_OF_PIPE_BIT, 0, 0, null, 0, null, 1, &barrier);
        try vk(c.vkEndCommandBuffer(command));
        // zig-audit: acknowledge ptr_cast
        // reason: The device dispatch returns precisely this named extension ABI.
        const get_modifier: c.PFN_vkGetImageDrmFormatModifierPropertiesEXT = @ptrCast(c.vkGetDeviceProcAddr(device, "vkGetImageDrmFormatModifierPropertiesEXT"));
        // zig-audit: acknowledge ptr_cast
        // reason: The device dispatch returns precisely this named extension ABI.
        const get_fd: c.PFN_vkGetMemoryFdKHR = @ptrCast(c.vkGetDeviceProcAddr(device, "vkGetMemoryFdKHR"));
        var actual: c.VkImageDrmFormatModifierPropertiesEXT = .{ .sType = c.VK_STRUCTURE_TYPE_IMAGE_DRM_FORMAT_MODIFIER_PROPERTIES_EXT };
        try vk((get_modifier orelse return error.ModifierDispatch)(device, image.image, &actual));
        try equal(image.meta.modifier, actual.drmFormatModifier);
        try vk((get_fd orelse return error.MemoryFdDispatch)(device, &.{ .sType = c.VK_STRUCTURE_TYPE_MEMORY_GET_FD_INFO_KHR, .memory = image.memory, .handleType = c.VK_EXTERNAL_MEMORY_HANDLE_TYPE_DMA_BUF_BIT_EXT }, &image.fd));
        try expect(image.fd >= 0);
        const extent = c.lseek(image.fd, 0, c.SEEK_END);
        try expect(extent > 0);
        image.meta.extent = @intCast(extent);
        for (0..image.meta.planes) |i| {
            var layout: c.VkSubresourceLayout = undefined;
            c.vkGetImageSubresourceLayout(device, image.image, &.{ .aspectMask = @as(u32, c.VK_IMAGE_ASPECT_MEMORY_PLANE_0_BIT_EXT) << @as(u5, @intCast(i)) }, &layout);
            try expect(layout.rowPitch > 0 and layout.rowPitch <= std.math.maxInt(u32) and layout.offset <= std.math.maxInt(u32) and layout.offset < image.meta.extent);
            image.meta.offsets[i] = @intCast(layout.offset);
            image.meta.strides[i] = @intCast(layout.rowPitch);
            try out.print("vulkan_plane={d} offset={d} stride={d}\n", .{ i, image.meta.offsets[i], image.meta.strides[i] });
        }
        var submit: c.VkSubmitInfo = .{ .sType = c.VK_STRUCTURE_TYPE_SUBMIT_INFO, .commandBufferCount = 1, .pCommandBuffers = &command };
        if (pending) {
            // The producer consumes the already-submitted dependency on fd 3.
            // The exported semaphore below belongs to the real image write.
            try vk(c.vkCreateSemaphore(device, &.{ .sType = c.VK_STRUCTURE_TYPE_SEMAPHORE_CREATE_INFO }, null, &image.gate));
            // zig-audit: acknowledge ptr_cast
            // reason: Exact device extension entry point for temporary sync-file import.
            const import_fd: c.PFN_vkImportSemaphoreFdKHR = @ptrCast(c.vkGetDeviceProcAddr(device, "vkImportSemaphoreFdKHR"));
            try vk((import_fd orelse return error.SemaphoreImportDispatch)(device, &.{
                .sType = c.VK_STRUCTURE_TYPE_IMPORT_SEMAPHORE_FD_INFO_KHR,
                .semaphore = image.gate,
                .flags = c.VK_SEMAPHORE_IMPORT_TEMPORARY_BIT,
                .handleType = c.VK_EXTERNAL_SEMAPHORE_HANDLE_TYPE_SYNC_FD_BIT,
                .fd = dependency_fd,
            }));
            const ext: c.VkExportSemaphoreCreateInfo = .{ .sType = c.VK_STRUCTURE_TYPE_EXPORT_SEMAPHORE_CREATE_INFO, .handleTypes = c.VK_EXTERNAL_SEMAPHORE_HANDLE_TYPE_SYNC_FD_BIT };
            try vk(c.vkCreateSemaphore(device, &.{ .sType = c.VK_STRUCTURE_TYPE_SEMAPHORE_CREATE_INFO, .pNext = &ext }, null, &image.completion));
            const stage: c.VkPipelineStageFlags = c.VK_PIPELINE_STAGE_ALL_COMMANDS_BIT;
            submit.waitSemaphoreCount = 1;
            submit.pWaitSemaphores = &image.gate;
            submit.pWaitDstStageMask = &stage;
            submit.signalSemaphoreCount = 1;
            submit.pSignalSemaphores = &image.completion;
            try vk(c.vkQueueSubmit(image.queue, 1, &submit, null));
            // zig-audit: acknowledge ptr_cast
            // reason: The device dispatch returns precisely this named extension ABI.
            const export_fd: c.PFN_vkGetSemaphoreFdKHR = @ptrCast(c.vkGetDeviceProcAddr(device, "vkGetSemaphoreFdKHR"));
            try vk((export_fd orelse return error.SemaphoreFdDispatch)(device, &.{ .sType = c.VK_STRUCTURE_TYPE_SEMAPHORE_GET_FD_INFO_KHR, .semaphore = image.completion, .handleType = c.VK_EXTERNAL_SEMAPHORE_HANDLE_TYPE_SYNC_FD_BIT }, &image.fence));
            try expect(image.fence >= 0);
            var fence: c.struct_pollfd = .{ .fd = image.fence, .events = c.POLLIN };
            try equal(@as(c_int, 0), c.poll(&fence, 1, 0));
        } else {
            try vk(c.vkQueueSubmit(image.queue, 1, &submit, null));
            try vk(c.vkQueueWaitIdle(image.queue));
        }
        try out.print("vulkan_modifier={x:0>16} planes={d} extent={d} queue_idle={d} foreign_release_queued=1 pending_image_write={d}\n", .{ image.meta.modifier, image.meta.planes, image.meta.extent, @intFromBool(!pending), @intFromBool(pending) });
    }

    fn awaitWrite(image: *Image, out: *std.Io.Writer) !void {
        try expect(image.gate != null and image.fence >= 0);
        try vk(c.vkQueueWaitIdle(image.queue));
        var fence: c.struct_pollfd = .{ .fd = image.fence, .events = c.POLLIN };
        try expect(c.poll(&fence, 1, 2000) == 1 and fence.revents & c.POLLIN != 0);
        try out.writeAll("vulkan_image_write_completed=1\n");
    }

    fn finish(image: *Image) void {
        std.debug.assert(c.close(image.fd) == 0);
        if (image.fence >= 0) std.debug.assert(c.close(image.fence) == 0);
        if (image.gate != null) c.vkDestroySemaphore(image.device, image.gate, null);
        if (image.completion != null) c.vkDestroySemaphore(image.device, image.completion, null);
        c.vkDestroyCommandPool(image.device, image.pool, null);
        c.vkDestroyBuffer(image.device, image.staging, null);
        c.vkFreeMemory(image.device, image.stage_memory, null);
        c.vkDestroyImage(image.device, image.image, null);
        c.vkFreeMemory(image.device, image.memory, null);
        c.vkDestroyDevice(image.device, null);
        c.vkDestroyInstance(image.instance, null);
        image.* = .{};
    }
};

/// Receive the exact private fixture request, then export real DMA-BUF and optional sync_file.
pub fn run(init: std.process.Init, node: [:0]const u8, pending: bool) !void {
    if (pending) {
        const linux = std.os.linux;
        var info: c.struct_sync_file_info = .{};
        const query = linux.IOCTL.IOWR('>', 4, c.struct_sync_file_info);
        if (linux.errno(linux.ioctl(dependency_fd, query, @intFromPtr(&info))) != .SUCCESS or
            info.status != 0 or info.num_fences == 0) return error.PendingDependencyRequired;
    }
    const fd = c.open(node.ptr, c.O_RDWR | c.O_CLOEXEC);
    try expect(fd >= 0);
    var render_open = true;
    defer if (render_open) std.debug.assert(c.close(fd) == 0);
    var request: Request = undefined;
    try equal(@as(isize, @sizeOf(Request)), c.recv(c.STDIN_FILENO, &request, @sizeOf(Request), c.MSG_TRUNC));
    try expect(request.count > 0 and request.count <= modifier_limit and request.linear <= 1 and request.pending == @intFromBool(pending));
    const width = if (request.matrix_width != 0) request.matrix_width else side;
    const height = if (request.matrix_height != 0) request.matrix_height else side;
    try expect(width >= 4 and width <= 3840 and height > 0 and height <= 2160 and ((request.matrix_format == 0 and request.matrix_width == 0 and request.matrix_height == 0) or (request.matrix_width != 0 and request.matrix_height != 0 and (request.matrix_format == 0x34325258 or request.matrix_format == 0x34325241 or request.matrix_format == 0x34324241))));
    var buffer: [1024]u8 = undefined;
    var writer = std.Io.File.stdout().writerStreaming(init.io, &buffer);
    const out = &writer.interface;
    var image: Image = .{};
    try image.exportImage(fd, &request, width, height, out);
    var image_open = true;
    defer if (image_open) image.finish();
    var iov: c.struct_iovec = .{ .iov_base = &image.meta, .iov_len = @sizeOf(Metadata) };
    const fd_bytes: usize = if (request.pending != 0) 2 * @sizeOf(c_int) else @sizeOf(c_int);
    // Linux SCM_RIGHTS ancillary data is cmsghdr followed by ints, aligned to size_t.
    const Control = extern struct { header: c.struct_cmsghdr, fds: [2]c_int };
    var control: Control = .{ .header = .{ .cmsg_len = @sizeOf(c.struct_cmsghdr) + fd_bytes, .cmsg_level = c.SOL_SOCKET, .cmsg_type = c.SCM_RIGHTS }, .fds = .{ image.fd, image.fence } };
    const message: c.struct_msghdr = .{ .msg_iov = &iov, .msg_iovlen = 1, .msg_control = &control, .msg_controllen = std.mem.alignForward(usize, @sizeOf(c.struct_cmsghdr) + fd_bytes, @alignOf(c.struct_cmsghdr)) };
    try out.flush();
    const sent = c.sendmsg(c.STDIN_FILENO, &message, c.MSG_NOSIGNAL);
    if (request.pending != 0) {
        var peer: c.struct_pollfd = .{ .fd = c.STDIN_FILENO, .events = c.POLLIN };
        var command: u8 = 0;
        const authorized = sent == @sizeOf(Metadata) and c.poll(&peer, 1, 5000) == 1 and c.recv(c.STDIN_FILENO, &command, 1, c.MSG_TRUNC) == 1 and command == 'G';
        // Even on peer failure, retire the submitted work before destroying the device.
        try image.awaitWrite(out);
        if (!authorized or c.send(c.STDIN_FILENO, "D", 1, c.MSG_NOSIGNAL) != 1) {
            image.finish();
            image_open = false;
            try out.flush();
            std.debug.print("Vulkan gate drained without authorized progress\n", .{});
            return error.GateNotAuthorized;
        }
    }
    try equal(@as(isize, @sizeOf(Metadata)), sent);
    var ack: u8 = 0;
    const received = c.recv(c.STDIN_FILENO, &ack, 1, c.MSG_TRUNC);
    image.finish();
    image_open = false;
    try equal(@as(c_int, 0), c.close(fd));
    render_open = false;
    try expect(received == 1 and ack == 'R');
    try out.writeAll("independent_vulkan_process_retired=1\n");
    try out.flush();
}
