// Compatibility guard for OpenSSL 1.x.
// RNRC stays on OpenSSL 1.0 / 1.1. OpenSSL 3 is not supported.

#ifndef BITCOIN_OPENSSL_COMPAT_H
#define BITCOIN_OPENSSL_COMPAT_H

#include <openssl/opensslv.h>

#if OPENSSL_VERSION_NUMBER >= 0x30000000L
#error "RNRC requires OpenSSL 1.x (1.0.1 or 1.1.1). OpenSSL 3 is not supported. Build OpenSSL 1.1.1 and pass OPENSSL_INCLUDE_PATH and OPENSSL_LIB_PATH."
#endif

#endif
