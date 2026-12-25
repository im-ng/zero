// Used as the `openssl` import when TLS support is disabled at build time. All
// code paths that use openssl are gated behind `has_openssl`, so nothing
// references this module.
