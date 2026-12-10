#!/usr/bin/env bash
# Copyright (c) 2026 Nicholas K. Dionysopoulos. MIT; see LICENSE.
#
# Experimental iOS host: cross-builds static OpenSSL, curl and PHP (embed SAPI, NTS) for iPadOS (iphoneos) and its
# simulator (iphonesimulator), compiles the C bridge (ios/Bridge/grafida_bridge.c) against them, and packs the result
# into ios/Artifacts/GrafidaPHP.xcframework, which a Swift package uses as a binaryTarget. Swift sees only
# grafida_bridge.h; no PHP header reaches the consumer.
#
# Usage: ios/scripts/build-php.sh [--slice iphoneos|iphonesimulator|all] [--clean]
#
# Environment: GRAFIDA_PHP_DOWNLOADS names a directory to take the source tarballs from when they are present there
# (they are still verified by SHA-256). Otherwise they are downloaded into ios/.build-php/downloads/.
# GRAFIDA_PHP_BUILD_ROOT moves the build tree (default /tmp/grafida-shell-ios-php; see below).
#
# The build tree is outside the checkout on purpose: PHP records its install prefix and configure command, OpenSSL its
# directories, and the compiler every __FILE__, so the build tree's path ends up inside the archives. Under the home
# directory that path names the person who built it, and the XCFramework is a published release asset. The script
# refuses to finish when the home directory appears anywhere in the XCFramework.
#
# The consumer's final link needs, besides the XCFramework: -lxml2 -lsqlite3 -lz -liconv -lresolv and
# -framework CoreFoundation -framework Security. (The script prints this list when it finishes.)
#
# The XCFramework is built only when both slices exist. Per slice, under the build tree: prefix/<slice>/ (installed
# libraries and headers), lib/<slice>/libGrafidaPHP.a (merged archive). The result is ios/Artifacts/GrafidaPHP.xcframework,
# with the licences of PHP, OpenSSL and curl in its LICENSES/ folder, and ios/Artifacts/GrafidaPHP.xcframework.zip, the
# release asset (docs/dev/RELEASE.md), whose SHA-256 is the checksum the root Package.swift names.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
IOS_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
BUILD_ROOT="${GRAFIDA_PHP_BUILD_ROOT:-/tmp/grafida-shell-ios-php}"
DOWNLOADS="$IOS_ROOT/.build-php/downloads"
SRC_ROOT="$BUILD_ROOT/src"
BRIDGE_DIR="$IOS_ROOT/Bridge"
ARTIFACTS="$IOS_ROOT/Artifacts"
XCFRAMEWORK="$ARTIFACTS/GrafidaPHP.xcframework"
ZIP="$ARTIFACTS/GrafidaPHP.xcframework.zip"
JOBS="$(sysctl -n hw.ncpu)"
MIN_IOS="17.0"

PHP_VERSION="8.4.28"
OPENSSL_VERSION="3.5.10"
CURL_VERSION="8.24.0"

# name|url|sha256, verified before every extraction.
SOURCES=(
	"php-8.4.28.tar.xz|https://www.php.net/distributions/php-8.4.28.tar.xz|0c8ec360e5dd8154f270b2fd50cd44ecc824e6ee39c85f911312b80d4daecd72"
	"openssl-3.5.10.tar.gz|https://github.com/openssl/openssl/releases/download/openssl-3.5.10/openssl-3.5.10.tar.gz|809c73022dfbda5dc7c6c6908cb838d59cbbace61c02f4e6b5cbf0b3c456ca03"
	"curl-8.24.0.tar.xz|https://github.com/curl/curl/releases/download/curl-8_24_0/curl-8.24.0.tar.xz|fc2186817a3966cc99567da5d7284bcd5ed0538d654a634f666ebeeeebe4b174"
)

SLICES=(iphoneos iphonesimulator)
DO_CLEAN=0

while (($#)); do
	case "$1" in
		--slice)
			shift
			case "${1:-}" in
				iphoneos | iphonesimulator) SLICES=("$1") ;;
				all) SLICES=(iphoneos iphonesimulator) ;;
				*) echo "Unknown slice: ${1:-}" >&2; exit 2 ;;
			esac
			;;
		--clean) DO_CLEAN=1 ;;
		*) echo "Unknown option: $1" >&2; exit 2 ;;
	esac
	shift
done

log() { printf '\n==> %s\n' "$*"; }

case "$BUILD_ROOT" in
	"$HOME" | "$HOME"/*)
		echo "The build tree must not be under the home directory ($BUILD_ROOT): its path is recorded in the archives." >&2
		exit 2
		;;
esac

# /tmp is shared with every account on the Mac: the build tree must be this account's own directory, not a symlink, and
# writable by no one else, or another account could place libraries in it that end up in a published XCFramework.
if [[ -L "$BUILD_ROOT" ]]; then
	echo "The build tree is a symlink ($BUILD_ROOT): remove it." >&2
	exit 2
fi
mkdir -p -m 700 "$BUILD_ROOT"
if [[ -L "$BUILD_ROOT" || ! -O "$BUILD_ROOT" ]]; then
	echo "The build tree ($BUILD_ROOT) is not this account's own directory: remove it, or set GRAFIDA_PHP_BUILD_ROOT." >&2
	exit 2
fi
chmod 700 "$BUILD_ROOT"

if ((DO_CLEAN)); then
	log "Cleaning $BUILD_ROOT (keeping downloads/)"
	rm -rf "$SRC_ROOT" "$BUILD_ROOT/prefix" "$BUILD_ROOT/work" "$BUILD_ROOT/lib" "$ARTIFACTS"
fi

mkdir -p "$DOWNLOADS" "$SRC_ROOT" "$BUILD_ROOT/prefix" "$BUILD_ROOT/work"

# ---------------------------------------------------------------------------------------------------------------------
# Sources
# ---------------------------------------------------------------------------------------------------------------------

verify_sources() {
	local entry name url sha actual
	for entry in "${SOURCES[@]}"; do
		IFS='|' read -r name url sha <<<"$entry"
		if [[ ! -f "$DOWNLOADS/$name" && -n "${GRAFIDA_PHP_DOWNLOADS:-}" && -f "$GRAFIDA_PHP_DOWNLOADS/$name" ]]; then
			cp "$GRAFIDA_PHP_DOWNLOADS/$name" "$DOWNLOADS/$name"
		fi
		if [[ ! -f "$DOWNLOADS/$name" ]]; then
			log "Downloading $name"
			curl -fL --retry 3 -o "$DOWNLOADS/$name" "$url"
		fi
		actual="$(shasum -a 256 "$DOWNLOADS/$name" | awk '{print $1}')"
		if [[ "$actual" != "$sha" ]]; then
			echo "SHA-256 mismatch for $name: expected $sha, got $actual" >&2
			exit 1
		fi
	done
}

# Extracts a tarball into a pristine per-slice work directory, so the two slices never share a build tree.
extract() { # tarball slice -> prints directory
	local tarball="$1" slice="$2" dir="$BUILD_ROOT/work/$2"
	mkdir -p "$dir"
	tar -xf "$DOWNLOADS/$tarball" -C "$dir"
}

# ---------------------------------------------------------------------------------------------------------------------
# Slice environment
# ---------------------------------------------------------------------------------------------------------------------

set_slice() {
	SLICE="$1"
	case "$SLICE" in
		iphoneos)
			TARGET="arm64-apple-ios${MIN_IOS}"
			OPENSSL_TARGET="ios64-xcrun"
			OPENSSL_MINVER_FLAG="-mios-version-min=$MIN_IOS"
			;;
		iphonesimulator)
			TARGET="arm64-apple-ios${MIN_IOS}-simulator"
			OPENSSL_TARGET="iossimulator-arm64-xcrun"
			# The plain flag would tag the objects as device (platform iOS) and the simulator linker would reject them.
			OPENSSL_MINVER_FLAG="-mios-simulator-version-min=$MIN_IOS"
			;;
	esac
	SYSROOT="$(xcrun --sdk "$SLICE" --show-sdk-path)"
	PREFIX="$BUILD_ROOT/prefix/$SLICE"
	WORK="$BUILD_ROOT/work/$SLICE"
	mkdir -p "$PREFIX" "$WORK"

	# The target and sysroot live in CC itself so that every configure link test uses them.
	CC_BIN="$(xcrun --sdk "$SLICE" -f clang)"
	CXX_BIN="$(xcrun --sdk "$SLICE" -f clang++)"
	AR_BIN="$(xcrun --sdk "$SLICE" -f ar)"
	RANLIB_BIN="$(xcrun --sdk "$SLICE" -f ranlib)"

	# Frameworks that libcurl (OpenSSL backend + Apple SecTrust) needs at the final link.
	# PHP's PHP_EVAL_LIBLINE silently drops "-framework X" pairs from CURL_LIBS, so they go through LIBS instead.
	CURL_FRAMEWORKS=(-framework CoreFoundation -framework Security)

	# Autoconf only believes it is cross-compiling when --build and --host differ as strings. The build machine is
	# arm64 macOS too, so with equal aliases configure would try to run iOS test binaries.
	CROSS_ARGS=("--build=aarch64-apple-darwin$(uname -r)" "--host=aarch64-apple-darwin")
}

# Environment shared by every autoconf configure. Never let Homebrew's macOS libraries or pkg-config leak in.
autoconf_env() {
	env \
		CC="$CC_BIN -target $TARGET -isysroot $SYSROOT" \
		CXX="$CXX_BIN -target $TARGET -isysroot $SYSROOT" \
		CPP="$CC_BIN -target $TARGET -isysroot $SYSROOT -E" \
		AR="$AR_BIN" RANLIB="$RANLIB_BIN" \
		CFLAGS="-O2 -fno-common" \
		LDFLAGS="" \
		PKG_CONFIG=/usr/bin/false PKG_CONFIG_LIBDIR=/nonexistent PKG_CONFIG_PATH= \
		"$@"
}

# ---------------------------------------------------------------------------------------------------------------------
# OpenSSL
# ---------------------------------------------------------------------------------------------------------------------

build_openssl() {
	log "[$SLICE] OpenSSL $OPENSSL_VERSION"
	[[ -f "$PREFIX/lib/libcrypto.a" && -f "$PREFIX/lib/libssl.a" ]] && { echo "already built"; return; }
	rm -rf "$WORK/openssl-$OPENSSL_VERSION"
	extract "openssl-$OPENSSL_VERSION.tar.gz" "$SLICE"
	(
		cd "$WORK/openssl-$OPENSSL_VERSION"
		# no-async: iOS has no usable makecontext. no-dso/no-engine: nothing is loaded dynamically in a static app.
		# The *-version-min flags make the objects carry minos 17.0 (and the simulator platform tag via the SDK).
		# CC is set by the target to "xcrun -sdk <sdk> cc", which already selects the right sysroot.
		./Configure "$OPENSSL_TARGET" no-shared no-tests no-apps no-docs no-dso no-engine no-async no-ui-console \
			"$OPENSSL_MINVER_FLAG" --prefix="$PREFIX" --openssldir="$PREFIX/ssl"
		make -j"$JOBS" build_libs
		make install_dev
	)
}

# ---------------------------------------------------------------------------------------------------------------------
# curl
# ---------------------------------------------------------------------------------------------------------------------

build_curl() {
	log "[$SLICE] curl $CURL_VERSION"
	if [[ -f "$PREFIX/lib/libcurl.a" ]]; then echo "already built"; return; fi
	rm -rf "$WORK/curl-$CURL_VERSION"
	extract "curl-$CURL_VERSION.tar.xz" "$SLICE"
	(
		cd "$WORK/curl-$CURL_VERSION"
		# --with-apple-sectrust: certificates are verified by the OS trust store, so the app bundles no CA file.
		# The --without-ca-* options keep configure from baking in host paths.
		autoconf_env ./configure "${CROSS_ARGS[@]}" --prefix="$PREFIX" \
			--disable-shared --enable-static \
			--with-openssl="$PREFIX" --with-apple-sectrust --with-zlib="$SYSROOT/usr" \
			--without-libpsl --without-brotli --without-zstd --without-nghttp2 --without-libidn2 --without-librtmp \
			--without-ca-bundle --without-ca-path --without-ca-fallback \
			--disable-ldap --disable-ldaps --disable-rtsp --disable-dict --disable-telnet --disable-tftp \
			--disable-pop3 --disable-imap --disable-smtp --disable-gopher --disable-mqtt --disable-smb \
			--disable-docs --disable-manual
		# Only the library: the curl tool and its tests are of no use inside an app.
		make -j"$JOBS" -C lib
		make -C lib install
		make -C include install
		make install-binSCRIPTS install-pkgconfigDATA 2>/dev/null || true
	)
}

# ---------------------------------------------------------------------------------------------------------------------
# PHP
# ---------------------------------------------------------------------------------------------------------------------

# Cache variables that configure cannot determine while cross-compiling. Each value is what a native macOS configure
# of the same PHP gets (same libc family), unless a comment says otherwise.
PHP_CACHE_VARS=(
	# Run-time probes that cannot execute while cross-compiling. Each value is what a native macOS configure of the
	# same PHP, with the same extension list, reported (diffed via php_config.h). The iOS libc is the Darwin libc.
	php_cv_func_getaddrinfo=yes # else PHP falls back to its own, older, resolver code paths
	php_cv_have_flush_io=yes
	php_cv_have_write_stdout=yes
	php_cv_have_stack_limit=yes # enables zend.max_allowed_stack_size checks through pthread_get_stackaddr_np
	ac_cv_func_fnmatch_works=yes
	php_cv_sizeof_intmax_t=8
	php_cv_iconv_ignore=yes # the cross default "no" would define ICONV_BROKEN_IGNORE
	# posix_spawn_file_actions_addchdir[_np] link fine but the iOS SDK marks both API_UNAVAILABLE(ios): compile error.
	ac_cv_func_posix_spawn_file_actions_addchdir=no
	ac_cv_func_posix_spawn_file_actions_addchdir_np=no
)

build_php() {
	log "[$SLICE] PHP $PHP_VERSION"
	if [[ -f "$PREFIX/lib/libphp.a" ]]; then echo "already built"; return; fi
	rm -rf "$WORK/php-$PHP_VERSION"
	extract "php-$PHP_VERSION.tar.xz" "$SLICE"
	local php_dir="$WORK/php-$PHP_VERSION"
	(
		cd "$php_dir"
		# libxml2 and sqlite3 come from the SDK, which -isysroot does not remap for -I/usr/include style paths.
		# SQLITE_CFLAGS must be non-empty or PKG_CHECK_MODULES ignores it and calls pkg-config.
		# --with-iconv=<SDK>/usr: iconv lives in libiconv.tbd, not in libSystem, so the libc probe fails and the path probe finds the stub.
		# --with-sqlite3: joomla/database's SqliteDriver::isSupported() wants the SQLite3 class besides PDO (found in Spike A).
		# CURL_FEATURES stands in for `pkg-config --variable=supported_features libcurl` (PHP checks it for SSL).
		autoconf_env \
			LIBXML_CFLAGS="-I$SYSROOT/usr/include/libxml2" LIBXML_LIBS="-lxml2" \
			SQLITE_CFLAGS="-I$SYSROOT/usr/include" SQLITE_LIBS="-lsqlite3" \
			CURL_FEATURES="SSL" \
			CURL_CFLAGS="-I$PREFIX/include" \
			CURL_LIBS="-L$PREFIX/lib -lcurl -lssl -lcrypto -lz" LIBS="${CURL_FRAMEWORKS[*]}" \
			OPENSSL_CFLAGS="-I$PREFIX/include" OPENSSL_LIBS="-L$PREFIX/lib -lssl -lcrypto" \
			${PHP_CACHE_VARS[@]+"${PHP_CACHE_VARS[@]}"} \
			./configure "${CROSS_ARGS[@]}" --prefix="$PREFIX" \
			--disable-all --enable-embed=static --disable-cli --disable-cgi --disable-phpdbg --disable-fpm \
			--disable-zts --disable-opcache --without-pear --disable-dtrace --without-valgrind \
			--without-pcre-jit --disable-zend-signals \
			--enable-ctype --enable-dom --enable-filter --with-iconv="$SYSROOT/usr" --with-libxml --enable-xml \
			--enable-mbstring --disable-mbregex --with-curl --with-openssl --enable-pdo --with-pdo-sqlite --with-sqlite3
		make -j"$JOBS"
		mkdir -p "$PREFIX/lib"
		cp libs/libphp.a "$PREFIX/lib/libphp.a"
		make install-headers
	)
}

# ---------------------------------------------------------------------------------------------------------------------
# Bridge and packaging
# ---------------------------------------------------------------------------------------------------------------------

# Compiles the C bridge against the slice's PHP headers and merges every static library into one archive.
build_bridge() {
	log "[$SLICE] bridge and libGrafidaPHP.a"
	local inc="$PREFIX/include/php" out="$BUILD_ROOT/lib/$SLICE" obj
	mkdir -p "$out"
	obj="$WORK/grafida_bridge.o"
	"$CC_BIN" -target "$TARGET" -isysroot "$SYSROOT" -O2 -DZEND_ENABLE_STATIC_TSRMLS_CACHE=1 \
		-I"$PREFIX/include" -I"$inc" -I"$inc/main" -I"$inc/Zend" -I"$inc/TSRM" -I"$inc/ext" -I"$inc/ext/date/lib" \
		-I"$inc/sapi/embed" -I"$BRIDGE_DIR" -c "$BRIDGE_DIR/grafida_bridge.c" -o "$obj"
	# libtool warns about members without symbols and, possibly, duplicate member names between the archives: both are
	# harmless, every member is kept.
	xcrun --sdk "$SLICE" libtool -static -o "$out/libGrafidaPHP.a" \
		"$PREFIX/lib/libphp.a" "$PREFIX/lib/libcurl.a" "$PREFIX/lib/libssl.a" "$PREFIX/lib/libcrypto.a" "$obj"
}

# Packs both slices into the XCFramework, with only the bridge header and the module map as headers.
build_xcframework() {
	local hdrs="$BUILD_ROOT/headers"
	if [[ ! -f "$BUILD_ROOT/lib/iphoneos/libGrafidaPHP.a" || ! -f "$BUILD_ROOT/lib/iphonesimulator/libGrafidaPHP.a" ]]; then
		echo "Only one slice is built: the XCFramework needs both, skipping it."
		return
	fi
	log "GrafidaPHP.xcframework"
	rm -rf "$hdrs" "$XCFRAMEWORK"
	mkdir -p "$hdrs" "$ARTIFACTS"
	cp "$BRIDGE_DIR/grafida_bridge.h" "$BRIDGE_DIR/module.modulemap" "$hdrs/"
	xcodebuild -create-xcframework \
		-library "$BUILD_ROOT/lib/iphoneos/libGrafidaPHP.a" -headers "$hdrs" \
		-library "$BUILD_ROOT/lib/iphonesimulator/libGrafidaPHP.a" -headers "$hdrs" \
		-output "$XCFRAMEWORK"
	add_licences
	refuse_home
	rm -f "$ZIP"
	# One top-level item, GrafidaPHP.xcframework, as SwiftPM expects of a binary target's archive.
	(cd "$ARTIFACTS" && ditto -c -k --sequesterRsrc --keepParent GrafidaPHP.xcframework "$ZIP")
	echo "Built $XCFRAMEWORK"
	echo "Built $ZIP"
	echo "SHA-256 (the checksum in Package.swift): $(shasum -a 256 "$ZIP" | awk '{print $1}')"
	echo "The consumer must link: -lxml2 -lsqlite3 -lz -liconv -lresolv -framework CoreFoundation -framework Security"
}

# The upstream licences, from the extracted sources, and a notice naming what the archive holds.
add_licences() {
	local dir="$XCFRAMEWORK/LICENSES" src="$BUILD_ROOT/work/iphoneos"
	mkdir -p "$dir"
	cp "$src/php-$PHP_VERSION/LICENSE" "$dir/PHP-LICENSE.txt"
	cp "$src/php-$PHP_VERSION/README.REDIST.BINS" "$dir/PHP-README.REDIST.BINS.txt"
	cp "$src/openssl-$OPENSSL_VERSION/LICENSE.txt" "$dir/OpenSSL-LICENSE.txt"
	cp "$src/curl-$CURL_VERSION/COPYING" "$dir/curl-COPYING.txt"
	cat >"$dir/NOTICE.txt" <<EOF
GrafidaPHP.xcframework (grafida/shell, experimental iOS host) holds static libraries built from:

- PHP $PHP_VERSION (embed SAPI): the PHP License 3.01, PHP-LICENSE.txt. The third-party libraries bundled in PHP's
  sources, and their licences, are listed in PHP-README.REDIST.BINS.txt.
- OpenSSL $OPENSSL_VERSION: the Apache License 2.0, OpenSSL-LICENSE.txt.
- curl $CURL_VERSION: the curl licence, curl-COPYING.txt.
- grafida/shell's C bridge (ios/Bridge): the MIT licence of grafida/shell.

The sources, verified by SHA-256 before the build, are named in grafida/shell's ios/scripts/build-php.sh.
EOF
}

# Refuses an XCFramework that holds the home directory (see the top of this file).
refuse_home() {
	local found
	found="$(grep -rlF -- "$HOME" "$XCFRAMEWORK" || true)"
	if [[ -n "$found" ]]; then
		echo "The home directory appears in: $found" >&2
		echo "Build with GRAFIDA_PHP_BUILD_ROOT outside it." >&2
		exit 1
	fi
}

verify_sources
for slice in "${SLICES[@]}"; do
	set_slice "$slice"
	build_openssl
	build_curl
	build_php
	build_bridge
done
build_xcframework
