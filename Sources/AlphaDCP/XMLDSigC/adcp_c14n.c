#include "adcp_c14n.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <libxml/parser.h>
#include <libxml/tree.h>
#include <libxml/c14n.h>
#include <libxml/xmlsave.h>

static const xmlChar *DSIG_NS = (const xmlChar *)"http://www.w3.org/2000/09/xmldsig#";

/// First element named `name` in the XML-DSig namespace, depth first.
static xmlNodePtr find_dsig(xmlNodePtr node, const char *name) {
    for (xmlNodePtr n = node; n; n = n->next) {
        if (n->type == XML_ELEMENT_NODE && n->ns && xmlStrEqual(n->ns->href, DSIG_NS)
            && xmlStrEqual(n->name, (const xmlChar *)name))
            return n;
        if (n->type == XML_ELEMENT_NODE) {
            xmlNodePtr hit = find_dsig(n->children, name);
            if (hit) return hit;
        }
    }
    return NULL;
}

/// Visibility for the SignedInfo subset: the node itself, everything below
/// it, and the attribute and namespace nodes of those elements.
static int in_subtree(void *user_data, xmlNodePtr node, xmlNodePtr parent) {
    xmlNodePtr root = (xmlNodePtr)user_data;
    xmlNodePtr n = (node && node->type == XML_NAMESPACE_DECL) ? parent : node;
    if (n && (n->type == XML_ATTRIBUTE_NODE)) n = n->parent;
    for (; n; n = n->parent) {
        if (n == root) return 1;
    }
    return 0;
}

static int c14n_to_buffer(xmlDocPtr doc, xmlC14NIsVisibleCallback cb, void *ud,
                          unsigned char **out, size_t *outLength) {
    xmlBufferPtr buf = xmlBufferCreate();
    if (!buf) return -1;
    xmlOutputBufferPtr ob = xmlOutputBufferCreateBuffer(buf, NULL);
    if (!ob) { xmlBufferFree(buf); return -1; }
    int rc = xmlC14NExecute(doc, cb, ud, XML_C14N_1_0, NULL, 0, ob);
    xmlOutputBufferClose(ob);
    if (rc < 0) { xmlBufferFree(buf); return -1; }
    size_t len = (size_t)xmlBufferLength(buf);
    *out = malloc(len ? len : 1);
    if (!*out) { xmlBufferFree(buf); return -1; }
    memcpy(*out, xmlBufferContent(buf), len);
    *outLength = len;
    xmlBufferFree(buf);
    return 0;
}

int adcp_c14n_signature_parts(const char *xml, size_t xmlLength,
                              unsigned char **document, size_t *documentLength,
                              unsigned char **signedInfo, size_t *signedInfoLength,
                              char *err, size_t errCapacity) {
    *document = NULL; *signedInfo = NULL;
    *documentLength = 0; *signedInfoLength = 0;
    // No NOBLANKS: whitespace text nodes are part of what was signed.
    // XML_PARSE_NONET: a validator never fetches anything.
    xmlDocPtr doc = xmlReadMemory(xml, (int)xmlLength, NULL, NULL, XML_PARSE_NONET);
    if (!doc) { snprintf(err, errCapacity, "the document is not well-formed XML"); return 1; }

    xmlNodePtr root = xmlDocGetRootElement(doc);
    xmlNodePtr sig = find_dsig(root ? root->children : NULL, "Signature");
    if (!sig) { snprintf(err, errCapacity, "no ds:Signature element"); xmlFreeDoc(doc); return 2; }
    xmlNodePtr si = find_dsig(sig->children, "SignedInfo");
    if (!si) { snprintf(err, errCapacity, "no ds:SignedInfo element"); xmlFreeDoc(doc); return 3; }

    // SignedInfo first, while it is still attached: its canonical form
    // carries the namespace declarations in scope from its ancestors.
    if (c14n_to_buffer(doc, in_subtree, si, signedInfo, signedInfoLength) != 0) {
        snprintf(err, errCapacity, "canonicalising SignedInfo failed");
        xmlFreeDoc(doc); return 4;
    }
    // The enveloped-signature transform: the document without the Signature
    // element. The whitespace around it stays — it was there when signed.
    xmlUnlinkNode(sig);
    xmlFreeNode(sig);
    if (c14n_to_buffer(doc, NULL, NULL, document, documentLength) != 0) {
        snprintf(err, errCapacity, "canonicalising the document failed");
        free(*signedInfo); *signedInfo = NULL;
        xmlFreeDoc(doc); return 5;
    }
    xmlFreeDoc(doc);
    return 0;
}

void adcp_c14n_free(void *p) { free(p); }
