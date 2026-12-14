#!/bin/bash
#
# Builds the ClairMeta runtime AlphaDCP ships inside its app bundle:
# a relocatable CPython with ClairMeta and everything it imports.
#
#   bash scripts/build-clairmeta-runtime.sh      → vendor/clairmeta-runtime/
#
# Why it exists. QC is why most operators open AlphaDCP, and ClairMeta is a
# Python package: until 1.4.7 the app looked for a Python on the machine that
# happened to have it, and offered to install one (File ▸ Install ClairMeta)
# when none did. On a finishing suite that had never been through that sheet,
# QC answered "ClairMeta not found". Shipping the interpreter with the app
# removes the question.
#
# What it produces is NOT committed: ~3000 files that are a function of the
# two pins below. `package-manual.sh` builds it when it is missing and refuses
# to package AlphaDCP without it.
#
# Pins — both are checked, so a build either reproduces or stops:
#   * the interpreter: one release of astral-sh/python-build-standalone,
#     by sha256;
#   * the packages: scripts/clairmeta-requirements.txt, every wheel by hash.
#
# arm64 only, like the other bundled helpers (Grok). An Intel Mac cannot run
# it, `DCPValidator` notices, and the installer sheet is still there.
#
# Licences travel with the files: CPython's LICENSE.txt and each package's
# *.dist-info are kept, and FreeType's beside its library. dicttoxml is GPL-2
# and pycountry LGPL-2.1; both are
# run in this separate interpreter process, never linked into the app — the
# same arrangement as Grok. THIRD-PARTY.md lists them.

set -euo pipefail
cd "$(dirname "$0")/.."

PYTHON_VERSION="3.12.16"
PBS_RELEASE="20261110"
PBS_SHA256="2f11b8aa3726bdbd87dd9eb76568412faddf4f47e26913fa45d6a2e424972acd"
PBS_ASSET="cpython-${PYTHON_VERSION}+${PBS_RELEASE}-aarch64-apple-darwin-install_only_stripped.tar.gz"
PBS_URL="https://github.com/astral-sh/python-build-standalone/releases/download/${PBS_RELEASE}/${PBS_ASSET/+/%2B}"

REQUIREMENTS="scripts/clairmeta-requirements.txt"
OUT="vendor/clairmeta-runtime"
WORK=".build/clairmeta-runtime-work"
PYLIB="lib/python${PYTHON_VERSION%.*}"

echo "==> ClairMeta runtime: CPython ${PYTHON_VERSION} (${PBS_RELEASE}), arm64"
rm -rf "${WORK}"
mkdir -p "${WORK}"

echo "==> Downloading the interpreter..."
curl -fsSL -o "${WORK}/python.tar.gz" "${PBS_URL}"
actual="$(shasum -a 256 "${WORK}/python.tar.gz" | awk '{print $1}')"
if [ "${actual}" != "${PBS_SHA256}" ]; then
    echo "✗ ${PBS_ASSET}: sha256 ${actual}" >&2
    echo "  expected            ${PBS_SHA256}" >&2
    exit 1
fi
tar xzf "${WORK}/python.tar.gz" -C "${WORK}"
RT="${WORK}/python"
PY="${RT}/bin/python3"

echo "==> Installing ClairMeta (hash-pinned)..."
# --no-compile: the bytecode is written once, below, after the pruning.
PIP_DISABLE_PIP_VERSION_CHECK=1 "${PY}" -m pip install --quiet \
    --only-binary=:all: --require-hashes --no-deps --no-compile \
    -r "${REQUIREMENTS}"

echo "==> Pruning what QC never imports..."
# The build tooling and the interactive parts of the standard library. pip
# goes last, having done its work: nothing installs into a signed app.
"${PY}" -m pip uninstall --quiet --yes pip >/dev/null 2>&1 || true
rm -rf "${RT}/include" "${RT}/share" \
       "${RT}/lib/pkgconfig" \
       "${RT}/${PYLIB}/test" "${RT}/${PYLIB}/idlelib" "${RT}/${PYLIB}/tkinter" \
       "${RT}/${PYLIB}/turtledemo" "${RT}/${PYLIB}/turtle.py" \
       "${RT}/${PYLIB}/ensurepip" "${RT}/${PYLIB}/lib2to3" \
       "${RT}/${PYLIB}/pydoc_data" \
       "${RT}/${PYLIB}"/config-*-darwin \
       "${RT}/${PYLIB}/lib-dynload"/_tkinter*.so \
       "${RT}/${PYLIB}/site-packages/pip" "${RT}/${PYLIB}/site-packages"/pip-*.dist-info \
       "${RT}/${PYLIB}/site-packages/setuptools" "${RT}/${PYLIB}/site-packages"/setuptools-*.dist-info \
       "${RT}/${PYLIB}/site-packages/pkg_resources" \
       "${RT}/${PYLIB}/site-packages/_distutils_hack" \
       "${RT}/${PYLIB}/site-packages/distutils-precedence.pth"
rm -rf "${RT}"/lib/tcl* "${RT}"/lib/tk* "${RT}"/lib/itcl* "${RT}"/lib/thread* \
       "${RT}"/lib/libtcl* "${RT}"/lib/libtk* 2>/dev/null || true
# The interpreter is linked statically; this second copy of it (17 MB) is for
# programs that embed Python, and nothing here does.
rm -f "${RT}"/lib/libpython*.dylib
# pycountry's translations of country and language names into every language
# (20 MB). ClairMeta looks languages up by code; it never asks for a
# translation, and the databases it reads are kept.
rm -rf "${RT}/${PYLIB}/site-packages/pycountry/locales" \
       "${RT}/${PYLIB}/site-packages/pycountry/tests" \
       "${RT}/${PYLIB}/site-packages/lxml/includes" \
       "${RT}/${PYLIB}/site-packages/freetype/__pyinstaller"
find "${RT}/bin" -mindepth 1 ! -name 'python' ! -name 'python3' \
     ! -name "python${PYTHON_VERSION%.*}" -delete
find "${RT}" -name '__pycache__' -type d -prune -exec rm -rf {} +
find "${RT}" \( -name '*.a' -o -name '*.o' \) -type f -delete

# Universal wheels carry an x86_64 half this interpreter can never load.
while IFS= read -r -d '' f; do
    if lipo -archs "$f" 2>/dev/null | grep -q 'x86_64'; then
        lipo -thin arm64 "$f" -output "$f.arm64" && mv "$f.arm64" "$f"
    fi
done < <(find "${RT}" -type f \( -name '*.so' -o -name '*.dylib' \) -print0)

# freetype-py's wheel carries FreeType itself (libfreetype.dylib), whose own
# licence is not in the wheel's dist-info. FreeType is dual-licensed and is used
# here under the FreeType License (FTL); both upstream texts, unmodified, go
# beside the library (licenses/FreeType/, see THIRD-PARTY.md).
cp licenses/FreeType/LICENSE.TXT "${RT}/${PYLIB}/site-packages/freetype/FREETYPE-LICENSE.TXT"
cp licenses/FreeType/FTL.TXT "${RT}/${PYLIB}/site-packages/freetype/FTL.TXT"

echo "==> Compiling bytecode..."
# Into the bundle, before it is signed: Python would otherwise write
# __pycache__ beside each module on first import, inside a signed app, which
# breaks its seal. unchecked-hash, because a .pyc that records its source's
# mtime is stale the moment the bundle is zipped and unpacked somewhere else.
"${PY}" -m compileall -q --invalidation-mode unchecked-hash "${RT}/${PYLIB}" >/dev/null

echo "==> Checking it runs..."
PYTHONDONTWRITEBYTECODE=1 "${PY}" -W ignore - <<'CHECK' 2>/dev/null
import clairmeta, lxml.etree, cryptography, freetype, pycountry, dicttoxml, xmltodict, dateutil
from clairmeta.dcp import DCP
assert pycountry.languages.get(alpha_2="fr").name == "French"
assert pycountry.languages.lookup("nld").alpha_2 == "nl"
print("    clairmeta", clairmeta.__version__, "· lxml", lxml.etree.__version__,
      "· cryptography", cryptography.__version__, "· freetype", freetype.version())
CHECK

{
    echo "ClairMeta runtime for AlphaDCP"
    echo "built:        $(date -u '+%Y-%m-%dT%H:%M:%SZ')"
    echo "interpreter:  CPython ${PYTHON_VERSION}, python-build-standalone ${PBS_RELEASE}, arm64"
    echo "              sha256 ${PBS_SHA256}"
    echo "packages:"
    grep -E '^[A-Za-z0-9_.-]+==' "${REQUIREMENTS}" | sed -E 's/ *\\$//; s/^/  /'
} > "${RT}/BUILD-INFO.txt"

rm -rf "${OUT}"
mkdir -p "$(dirname "${OUT}")"
mv "${RT}" "${OUT}"
rm -rf "${WORK}"
echo "==> ${OUT}: $(du -sh "${OUT}" | awk '{print $1}'), $(find "${OUT}" -type f | wc -l | tr -d ' ') files"
