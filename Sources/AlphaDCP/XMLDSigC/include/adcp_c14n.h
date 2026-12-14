#ifndef ADCP_C14N_H
#define ADCP_C14N_H

#include <stddef.h>

/// Canonical forms an enveloped XML signature is computed over (W3C
/// REC-xml-c14n-20010315, inclusive, without comments), produced by libxml2's
/// C14N — the implementation xmlsec1 uses.
///
/// `document` is the whole document with its first ds:Signature element
/// removed (the enveloped-signature transform). `signedInfo` is the
/// ds:SignedInfo subtree canonicalised as a document subset, so the namespace
/// declarations in scope on it are rendered as the specification requires.
///
/// Returns 0 on success. On failure returns non-zero and writes a message to
/// `err`. Both output buffers are malloc'd and must be released with
/// `adcp_c14n_free`.
int adcp_c14n_signature_parts(const char *xml, size_t xmlLength,
                              unsigned char **document, size_t *documentLength,
                              unsigned char **signedInfo, size_t *signedInfoLength,
                              char *err, size_t errCapacity);

void adcp_c14n_free(void *p);

#endif
