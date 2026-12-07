// Lists the DRM format modifiers a Vulkan device exposes for a few formats,
// and whether each one is dmabuf exportable/importable for typical usages.
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <vulkan/vulkan.h>

static void probe(VkPhysicalDevice pd, VkFormat fmt, const char *name) {
  VkDrmFormatModifierPropertiesListEXT list = { VK_STRUCTURE_TYPE_DRM_FORMAT_MODIFIER_PROPERTIES_LIST_EXT };
  VkFormatProperties2 fp = { VK_STRUCTURE_TYPE_FORMAT_PROPERTIES_2, &list };
  vkGetPhysicalDeviceFormatProperties2(pd, fmt, &fp);
  VkDrmFormatModifierPropertiesEXT *props = calloc(list.drmFormatModifierCount ? list.drmFormatModifierCount : 1, sizeof(*props));
  list.pDrmFormatModifierProperties = props;
  vkGetPhysicalDeviceFormatProperties2(pd, fmt, &fp);
  printf("%s: %u modifiers (linearTiling=0x%x optimalTiling=0x%x)\n", name,
         list.drmFormatModifierCount, fp.formatProperties.linearTilingFeatures,
         fp.formatProperties.optimalTilingFeatures);

  static const struct { const char *n; VkImageUsageFlags u; } usages[] = {
    { "sampled",              VK_IMAGE_USAGE_SAMPLED_BIT },
    { "sampled+xfer",         VK_IMAGE_USAGE_SAMPLED_BIT | VK_IMAGE_USAGE_TRANSFER_SRC_BIT | VK_IMAGE_USAGE_TRANSFER_DST_BIT },
    { "color+sampled+xfer",   VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT | VK_IMAGE_USAGE_SAMPLED_BIT | VK_IMAGE_USAGE_TRANSFER_SRC_BIT | VK_IMAGE_USAGE_TRANSFER_DST_BIT },
    { "color+samp+xfer+stor", VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT | VK_IMAGE_USAGE_SAMPLED_BIT | VK_IMAGE_USAGE_TRANSFER_SRC_BIT | VK_IMAGE_USAGE_TRANSFER_DST_BIT | VK_IMAGE_USAGE_STORAGE_BIT },
  };
  static const struct { const char *n; VkImageCreateFlags f; } flagsets[] = {
    { "noflags", 0 },
    { "mutable", VK_IMAGE_CREATE_MUTABLE_FORMAT_BIT },
  };

  for (uint32_t i = 0; i < list.drmFormatModifierCount; i++) {
    printf("  mod=0x%016llx planes=%u tilingFeatures=0x%x\n",
           (unsigned long long)props[i].drmFormatModifier,
           props[i].drmFormatModifierPlaneCount,
           props[i].drmFormatModifierTilingFeatures);
    for (size_t u = 0; u < sizeof(usages)/sizeof(usages[0]); u++) {
      for (size_t f = 0; f < sizeof(flagsets)/sizeof(flagsets[0]); f++) {
        VkPhysicalDeviceImageDrmFormatModifierInfoEXT mi = { VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_IMAGE_DRM_FORMAT_MODIFIER_INFO_EXT };
        mi.drmFormatModifier = props[i].drmFormatModifier;
        mi.sharingMode = VK_SHARING_MODE_EXCLUSIVE;
        VkPhysicalDeviceExternalImageFormatInfo ei = { VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_EXTERNAL_IMAGE_FORMAT_INFO, &mi };
        ei.handleType = VK_EXTERNAL_MEMORY_HANDLE_TYPE_DMA_BUF_BIT_EXT;
        VkFormat viewFormats[2] = { fmt, fmt };
        VkImageFormatListCreateInfo fl = { VK_STRUCTURE_TYPE_IMAGE_FORMAT_LIST_CREATE_INFO };
        fl.viewFormatCount = 1; fl.pViewFormats = viewFormats;
        if (flagsets[f].f & VK_IMAGE_CREATE_MUTABLE_FORMAT_BIT) mi.pNext = &fl;
        VkPhysicalDeviceImageFormatInfo2 ii = { VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_IMAGE_FORMAT_INFO_2, &ei };
        ii.format = fmt; ii.type = VK_IMAGE_TYPE_2D;
        ii.tiling = VK_IMAGE_TILING_DRM_FORMAT_MODIFIER_EXT;
        ii.usage = usages[u].u; ii.flags = flagsets[f].f;
        VkExternalImageFormatProperties ep = { VK_STRUCTURE_TYPE_EXTERNAL_IMAGE_FORMAT_PROPERTIES };
        VkImageFormatProperties2 ip = { VK_STRUCTURE_TYPE_IMAGE_FORMAT_PROPERTIES_2, &ep };
        VkResult r = vkGetPhysicalDeviceImageFormatProperties2(pd, &ii, &ip);
        printf("    %-22s %-8s -> vr=%d extFeatures=0x%x maxMips=%u maxLayers=%u\n",
               usages[u].n, flagsets[f].n, r,
               ep.externalMemoryProperties.externalMemoryFeatures,
               ip.imageFormatProperties.maxMipLevels, ip.imageFormatProperties.maxArrayLayers);
      }
    }
  }
  free(props);
}

int main(void) {
  VkApplicationInfo app = { VK_STRUCTURE_TYPE_APPLICATION_INFO };
  app.apiVersion = VK_API_VERSION_1_3;
  VkInstanceCreateInfo ici = { VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO };
  ici.pApplicationInfo = &app;
  VkInstance inst;
  if (vkCreateInstance(&ici, NULL, &inst) != VK_SUCCESS) { fprintf(stderr, "vkCreateInstance failed\n"); return 1; }
  uint32_t n = 8; VkPhysicalDevice pds[8];
  vkEnumeratePhysicalDevices(inst, &n, pds);
  for (uint32_t i = 0; i < n; i++) {
    VkPhysicalDeviceProperties p; vkGetPhysicalDeviceProperties(pds[i], &p);
    printf("=== device %u: %s (vendor 0x%x)\n", i, p.deviceName, p.vendorID);
    probe(pds[i], VK_FORMAT_B8G8R8A8_UNORM, "B8G8R8A8_UNORM");
    probe(pds[i], VK_FORMAT_B8G8R8A8_SRGB,  "B8G8R8A8_SRGB");
    probe(pds[i], VK_FORMAT_R8G8B8A8_UNORM, "R8G8B8A8_UNORM");
    probe(pds[i], VK_FORMAT_A2B10G10R10_UNORM_PACK32, "A2B10G10R10_UNORM");
    probe(pds[i], VK_FORMAT_R16G16B16A16_SFLOAT, "R16G16B16A16_SFLOAT");
    probe(pds[i], (VkFormat)1000470001, "A8_UNORM");
    probe(pds[i], VK_FORMAT_R8_UNORM, "R8_UNORM");
  }
  return 0;
}
