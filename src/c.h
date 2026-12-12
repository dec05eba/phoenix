#ifndef _GNU_SOURCE
#define _GNU_SOURCE
#endif

#define GL_GLEXT_PROTOTYPES
#include <GL/gl.h>
#include <GL/glext.h>

#include <EGL/egl.h>
#include <EGL/eglext.h>

#include <xkbcommon/xkbcommon.h>

#include <xcb/xcb.h>
#include <xcb/xkb.h>

#ifdef PHX_BACKEND_WAYLAND
#include <wayland-client.h>
#endif

#include <xf86drm.h>
#include <gbm.h>
#ifdef PHX_BACKEND_DRM
#include <xf86drmMode.h>
#include <drm_mode.h>
#include <drm_fourcc.h>
#endif

#include <sys/shm.h>
#include <sys/socket.h>

#include <sys/stat.h>
#include <fcntl.h>
