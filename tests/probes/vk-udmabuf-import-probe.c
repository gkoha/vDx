#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <linux/udmabuf.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <unistd.h>
#include <vulkan/vulkan.h>

static int make_udmabuf(size_t size, int *out_memfd)
{
    int mfd = memfd_create("vk-udmabuf-probe", MFD_ALLOW_SEALING);
    if (mfd < 0) { perror("memfd_create"); return -1; }
    if (ftruncate(mfd, (off_t)size) < 0) { perror("ftruncate"); close(mfd); return -1; }
    if (fcntl(mfd, F_ADD_SEALS, F_SEAL_SHRINK) < 0) { perror("F_SEAL_SHRINK"); close(mfd); return -1; }

    int ufd = open("/dev/udmabuf", O_RDWR);
    if (ufd < 0) { perror("open /dev/udmabuf"); close(mfd); return -1; }

    struct udmabuf_create c;
    memset(&c, 0, sizeof(c));
    c.memfd = (uint32_t)mfd;
    c.offset = 0;
    c.size = (uint64_t)size;
    int dmabuf = ioctl(ufd, UDMABUF_CREATE, &c);
    if (dmabuf < 0) { perror("UDMABUF_CREATE"); close(ufd); close(mfd); return -1; }
    close(ufd);
    *out_memfd = mfd;
    return dmabuf;
}

static void try_import(VkDevice dev, PFN_vkGetMemoryFdPropertiesKHR pfn_props,
                       const VkPhysicalDeviceMemoryProperties *mp,
                       int dmabuf, size_t size, VkBuffer buf,
                       int with_bda, int with_dedicated)
{
    VkMemoryFdPropertiesKHR fp = { VK_STRUCTURE_TYPE_MEMORY_FD_PROPERTIES_KHR };
    VkResult vr = pfn_props(dev, VK_EXTERNAL_MEMORY_HANDLE_TYPE_DMA_BUF_BIT_EXT, dmabuf, &fp);
    printf("[bda=%d ded=%d] vkGetMemoryFdPropertiesKHR vr=%d typeBits=0x%x\n",
           with_bda, with_dedicated, vr, fp.memoryTypeBits);
    if (vr != VK_SUCCESS) return;

    for (uint32_t i = 0; i < mp->memoryTypeCount; ++i) {
        if (!(fp.memoryTypeBits & (1u << i))) continue;
        int dupfd = dup(dmabuf);
        VkImportMemoryFdInfoKHR imp = { VK_STRUCTURE_TYPE_IMPORT_MEMORY_FD_INFO_KHR };
        imp.handleType = VK_EXTERNAL_MEMORY_HANDLE_TYPE_DMA_BUF_BIT_EXT;
        imp.fd = dupfd;

        VkMemoryAllocateFlagsInfo fl = { VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_FLAGS_INFO };
        fl.flags = with_bda ? VK_MEMORY_ALLOCATE_DEVICE_ADDRESS_BIT : 0;

        VkMemoryDedicatedAllocateInfo ded = { VK_STRUCTURE_TYPE_MEMORY_DEDICATED_ALLOCATE_INFO };
        ded.buffer = buf;

        void *chain = &imp;
        if (with_bda) { fl.pNext = chain; chain = &fl; }
        if (with_dedicated) { ded.pNext = chain; chain = &ded; }

        VkMemoryAllocateInfo ai = { VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO };
        ai.pNext = chain;
        ai.allocationSize = size;
        ai.memoryTypeIndex = i;

        VkDeviceMemory mem = VK_NULL_HANDLE;
        vr = vkAllocateMemory(dev, &ai, NULL, &mem);
        printf("  type=%u (flags=0x%x heap=%u): vkAllocateMemory vr=%d\n",
               i, mp->memoryTypes[i].propertyFlags, mp->memoryTypes[i].heapIndex, vr);
        if (vr == VK_SUCCESS) {
            vkFreeMemory(dev, mem, NULL);
        } else {
            close(dupfd);
        }
    }
}

int main(void)
{
    VkApplicationInfo app = { VK_STRUCTURE_TYPE_APPLICATION_INFO };
    app.apiVersion = VK_API_VERSION_1_3;
    VkInstanceCreateInfo ici = { VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO };
    ici.pApplicationInfo = &app;
    VkInstance inst = VK_NULL_HANDLE;
    if (vkCreateInstance(&ici, NULL, &inst) != VK_SUCCESS) { fprintf(stderr, "vkCreateInstance failed\n"); return 1; }

    uint32_t count = 0;
    vkEnumeratePhysicalDevices(inst, &count, NULL);
    VkPhysicalDevice *devs = calloc(count, sizeof(*devs));
    vkEnumeratePhysicalDevices(inst, &count, devs);

    VkPhysicalDevice pd = VK_NULL_HANDLE;
    for (uint32_t i = 0; i < count; ++i) {
        VkPhysicalDeviceProperties p;
        vkGetPhysicalDeviceProperties(devs[i], &p);
        printf("GPU[%u]: %s (vendor=0x%x)\n", i, p.deviceName, p.vendorID);
        if (p.vendorID == 0x10de) pd = devs[i];
    }
    if (!pd) { fprintf(stderr, "No NVIDIA GPU\n"); return 1; }

    VkPhysicalDeviceMemoryProperties mp;
    vkGetPhysicalDeviceMemoryProperties(pd, &mp);
    for (uint32_t i = 0; i < mp.memoryTypeCount; ++i)
        printf("  memType[%u]: flags=0x%x heap=%u\n", i, mp.memoryTypes[i].propertyFlags, mp.memoryTypes[i].heapIndex);

    float prio = 1.0f;
    VkDeviceQueueCreateInfo qci = { VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO };
    qci.queueCount = 1;
    qci.pQueuePriorities = &prio;

    const char *exts[] = {
        VK_KHR_EXTERNAL_MEMORY_FD_EXTENSION_NAME,
        VK_EXT_EXTERNAL_MEMORY_DMA_BUF_EXTENSION_NAME,
        VK_EXT_EXTERNAL_MEMORY_HOST_EXTENSION_NAME,
    };
    VkPhysicalDeviceVulkan12Features f12 = { VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_2_FEATURES };
    f12.bufferDeviceAddress = VK_TRUE;

    VkDeviceCreateInfo dci = { VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO };
    dci.pNext = &f12;
    dci.queueCreateInfoCount = 1;
    dci.pQueueCreateInfos = &qci;
    dci.enabledExtensionCount = 3;
    dci.ppEnabledExtensionNames = exts;

    VkDevice dev = VK_NULL_HANDLE;
    VkResult vr = vkCreateDevice(pd, &dci, NULL, &dev);
    if (vr != VK_SUCCESS) { fprintf(stderr, "vkCreateDevice vr=%d\n", vr); return 1; }

    PFN_vkGetMemoryFdPropertiesKHR pfn_fd_props =
        (PFN_vkGetMemoryFdPropertiesKHR)vkGetDeviceProcAddr(dev, "vkGetMemoryFdPropertiesKHR");
    PFN_vkGetMemoryHostPointerPropertiesEXT pfn_hp_props =
        (PFN_vkGetMemoryHostPointerPropertiesEXT)vkGetDeviceProcAddr(dev, "vkGetMemoryHostPointerPropertiesEXT");

    size_t size = 65536;
    int mfd = -1;
    int dmabuf = make_udmabuf(size, &mfd);
    if (dmabuf < 0) return 1;

    VkExternalMemoryBufferCreateInfo emb = { VK_STRUCTURE_TYPE_EXTERNAL_MEMORY_BUFFER_CREATE_INFO };
    emb.handleTypes = VK_EXTERNAL_MEMORY_HANDLE_TYPE_DMA_BUF_BIT_EXT;
    VkBufferCreateInfo bci = { VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO };
    bci.pNext = &emb;
    bci.size = size;
    bci.usage = VK_BUFFER_USAGE_TRANSFER_SRC_BIT | VK_BUFFER_USAGE_TRANSFER_DST_BIT | VK_BUFFER_USAGE_SHADER_DEVICE_ADDRESS_BIT;
    VkBuffer buf = VK_NULL_HANDLE;
    vr = vkCreateBuffer(dev, &bci, NULL, &buf);
    VkMemoryRequirements req;
    vkGetBufferMemoryRequirements(dev, buf, &req);
    printf("Buffer(DMA_BUF) vr=%d req.size=%llu align=%llu typeBits=0x%x\n",
           vr, (unsigned long long)req.size, (unsigned long long)req.alignment, req.memoryTypeBits);

    try_import(dev, pfn_fd_props, &mp, dmabuf, size, buf, 0, 0);
    try_import(dev, pfn_fd_props, &mp, dmabuf, size, buf, 1, 0);
    try_import(dev, pfn_fd_props, &mp, dmabuf, size, buf, 1, 1);

    // Also test VK_EXT_external_memory_host on mmap(memfd)
    void *ptr = mmap(NULL, size, PROT_READ | PROT_WRITE, MAP_SHARED, mfd, 0);
    if (ptr != MAP_FAILED && pfn_hp_props) {
        VkMemoryHostPointerPropertiesEXT hpp = { VK_STRUCTURE_TYPE_MEMORY_HOST_POINTER_PROPERTIES_EXT };
        vr = pfn_hp_props(dev, VK_EXTERNAL_MEMORY_HANDLE_TYPE_HOST_ALLOCATION_BIT_EXT, ptr, &hpp);
        printf("[HOST_PTR mmap(memfd)] props vr=%d typeBits=0x%x\n", vr, hpp.memoryTypeBits);
        if (vr == VK_SUCCESS) {
            for (uint32_t i = 0; i < mp.memoryTypeCount; ++i) {
                if (!(hpp.memoryTypeBits & (1u << i))) continue;
                VkImportMemoryHostPointerInfoEXT ihp = { VK_STRUCTURE_TYPE_IMPORT_MEMORY_HOST_POINTER_INFO_EXT };
                ihp.handleType = VK_EXTERNAL_MEMORY_HANDLE_TYPE_HOST_ALLOCATION_BIT_EXT;
                ihp.pHostPointer = ptr;
                VkMemoryAllocateFlagsInfo fl = { VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_FLAGS_INFO };
                fl.pNext = &ihp;
                fl.flags = VK_MEMORY_ALLOCATE_DEVICE_ADDRESS_BIT;
                VkMemoryAllocateInfo ai = { VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO };
                ai.pNext = &fl;
                ai.allocationSize = size;
                ai.memoryTypeIndex = i;
                VkDeviceMemory mem = VK_NULL_HANDLE;
                vr = vkAllocateMemory(dev, &ai, NULL, &mem);
                printf("  [HOST_PTR] type=%u flags=0x%x: vkAllocateMemory vr=%d\n",
                       i, mp.memoryTypes[i].propertyFlags, vr);
                if (vr == VK_SUCCESS) vkFreeMemory(dev, mem, NULL);
            }
        }
        munmap(ptr, size);
    }

    vkDestroyBuffer(dev, buf, NULL);
    close(dmabuf);
    close(mfd);
    vkDestroyDevice(dev, NULL);
    vkDestroyInstance(inst, NULL);
    return 0;
}
