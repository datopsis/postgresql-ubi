/* Test-only instrumentation for the actual libpq SSL_connect call. No keys,
 * certificates, application data or TLS session secrets are recorded. Compile
 * against libc/dl only, then resolve the image's own OpenSSL at runtime. */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <stdio.h>
#include <stdlib.h>

int SSL_connect(void *ssl)
{
    int (*connect_tls)(void *) = dlsym(RTLD_NEXT, "SSL_connect");
    long (*ctrl)(void *, int, long, void *) = dlsym(RTLD_NEXT, "SSL_ctrl");
    const char *(*group_name)(void *, int) = dlsym(RTLD_NEXT, "SSL_group_to_name");
    const char *(*version)(const void *) = dlsym(RTLD_NEXT, "SSL_get_version");
    const void *(*cipher)(const void *) = dlsym(RTLD_NEXT, "SSL_get_current_cipher");
    const char *(*cipher_name)(const void *) = dlsym(RTLD_NEXT, "SSL_CIPHER_get_name");
    if (!connect_tls || !ctrl || !group_name || !version || !cipher || !cipher_name)
        abort();
    /* Constrain only the explicit classical-only peer test. Keep the image's
     * normal OpenSSL configuration and provider policy in every invocation. */
    static void *configured_ssl;
    const char *groups = getenv("PQ_TEST_TLS_GROUPS");
    if (groups && *groups && configured_ssl != ssl) {
        /* OpenSSL 3.x SSL_CTRL_SET_GROUPS_LIST (public ssl.h ABI). */
        if (ctrl(ssl, 92, 0, (void *) groups) != 1)
            abort();
        configured_ssl = ssl;
    }
    int result = connect_tls(ssl);
    if (result == 1) {
        /* OpenSSL 3.x SSL_CTRL_GET_NEGOTIATED_GROUP (public ssl.h ABI). */
        int group = (int) ctrl(ssl, 134, 0, NULL);
        const char *name = group_name(ssl, group);
        if (!name)
            abort();
        fprintf(stderr, "libpq-negotiated protocol=%s group=%s cipher=%s\n",
                version(ssl), name, cipher_name(cipher(ssl)));
    }
    return result;
}
