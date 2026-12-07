// Lists the dma-buf import modifiers an EGL display on a DRM render node
// accepts for the fourccs QEMU uses for blob scanouts.
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <fcntl.h>
#include <gbm.h>
#include <EGL/egl.h>
#include <EGL/eglext.h>

#define FOURCC(a,b,c,d) ((unsigned)(a)|((unsigned)(b)<<8)|((unsigned)(c)<<16)|((unsigned)(d)<<24))

int main(int argc, char **argv) {
  const char *node = argc > 1 ? argv[1] : "/dev/dri/renderD129";
  int fd = open(node, O_RDWR);
  if (fd < 0) { perror(node); return 1; }
  struct gbm_device *gbm = gbm_create_device(fd);
  if (!gbm) { fprintf(stderr, "gbm_create_device failed\n"); return 1; }
  PFNEGLGETPLATFORMDISPLAYEXTPROC getdpy =
    (PFNEGLGETPLATFORMDISPLAYEXTPROC)eglGetProcAddress("eglGetPlatformDisplayEXT");
  EGLDisplay dpy = getdpy(EGL_PLATFORM_GBM_KHR, gbm, NULL);
  EGLint maj, min;
  if (!eglInitialize(dpy, &maj, &min)) { fprintf(stderr, "eglInitialize failed 0x%x\n", eglGetError()); return 1; }
  printf("node=%s EGL %d.%d vendor=%s\n", node, maj, min, eglQueryString(dpy, EGL_VENDOR));
  const char *ext = eglQueryString(dpy, EGL_EXTENSIONS);
  printf("dma_buf_import=%d import_modifiers=%d\n",
         !!strstr(ext, "EGL_EXT_image_dma_buf_import "), !!strstr(ext, "EGL_EXT_image_dma_buf_import_modifiers"));
  PFNEGLQUERYDMABUFMODIFIERSEXTPROC qmod =
    (PFNEGLQUERYDMABUFMODIFIERSEXTPROC)eglGetProcAddress("eglQueryDmaBufModifiersEXT");
  if (!qmod) { printf("no eglQueryDmaBufModifiersEXT\n"); return 0; }
  static const struct { const char *n; unsigned f; } fmts[] = {
    { "XRGB8888 (XR24)", FOURCC('X','R','2','4') }, { "ARGB8888 (AR24)", FOURCC('A','R','2','4') },
    { "XBGR8888 (XB24)", FOURCC('X','B','2','4') }, { "ABGR8888 (AB24)", FOURCC('A','B','2','4') },
  };
  for (unsigned i = 0; i < 4; i++) {
    EGLuint64KHR mods[64]; EGLBoolean ext_only[64]; EGLint n = 0;
    if (!qmod(dpy, fmts[i].f, 64, mods, ext_only, &n)) { printf("%s: query failed 0x%x\n", fmts[i].n, eglGetError()); continue; }
    printf("%s: %d modifiers\n", fmts[i].n, n);
    for (EGLint j = 0; j < n; j++) printf("  0x%016llx external_only=%d\n", (unsigned long long)mods[j], ext_only[j]);
  }
  return 0;
}
