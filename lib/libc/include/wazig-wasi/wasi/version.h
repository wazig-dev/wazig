#ifndef __WASI_VERSION_H
#define __WASI_VERSION_H

#ifndef __wasi__
#error <wasi/version.h> is only supported on WASI platforms.
#endif

// wasi-libc generates this file for one version of WASI. Here the compiler defines the version.
#if !defined(__wasip1__) && !defined(__wasip2__) && !defined(__wasip3__)
#error "Unknown WASI version"
#endif

// The version of WASI SDK that wazig's headers and C++ ABI match, as in `lib/compiler/wasi-sdk.zig`.
#define __wasi_sdk_major__ 34
#define __wasi_sdk_version__ "34.0"

#endif