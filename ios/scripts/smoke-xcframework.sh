#!/usr/bin/env bash
# Copyright (c) 2026 Nicholas K. Dionysopoulos. MIT; see LICENSE.
#
# Smoke test for ios/Artifacts/GrafidaPHP.xcframework: links the simulator slice into a tiny C program, runs it in a
# booted iOS simulator and checks that the embedded PHP 8.4 runs a script and has the curl extension.
#
# Usage: ios/scripts/smoke-xcframework.sh [simulator-udid]
# Without an argument, the first booted simulator is used.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB="$SCRIPT_DIR/../Artifacts/GrafidaPHP.xcframework/ios-arm64-simulator/libGrafidaPHP.a"
HEADERS="$SCRIPT_DIR/../Artifacts/GrafidaPHP.xcframework/ios-arm64-simulator/Headers"
SDK="$(xcrun --sdk iphonesimulator --show-sdk-path)"
UDID="${1:-booted}"

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

cat >"$WORK/smoke.c" <<'C'
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include "grafida_bridge.h"

static char *g_argv[2];
static int g_status;

static void *run(void *arg)
{
	(void) arg;
	g_status = grafida_php_run(g_argv[1], g_argv[0], -1, -1, -1, 1, g_argv);
	return NULL;
}

int main(int argc, char **argv)
{
	if (argc != 4) return 2;
	g_argv[0] = argv[1]; /* script */
	g_argv[1] = argv[2]; /* ini */
	pthread_attr_t attr;
	pthread_t thread;
	pthread_attr_init(&attr);
	pthread_attr_setstacksize(&attr, 16 * 1024 * 1024);
	pthread_create(&thread, &attr, run, NULL);
	pthread_join(thread, NULL);
	printf("grafida_php_run status %d\n", g_status);
	return g_status;
}
C

: >"$WORK/php.ini"
OUT="$WORK/out.txt"
cat >"$WORK/script.php" <<PHP
<?php
file_put_contents('$OUT', 'php=' . phpversion() . ' curl=' . var_export(extension_loaded('curl'), true) . ' openssl=' . var_export(extension_loaded('openssl'), true) . "\n");
PHP

xcrun --sdk iphonesimulator clang -target arm64-apple-ios17.0-simulator -isysroot "$SDK" -O1 -I"$HEADERS" \
	"$WORK/smoke.c" "$LIB" -lxml2 -lsqlite3 -lz -liconv -lresolv -framework CoreFoundation -framework Security \
	-o "$WORK/smoke"

xcrun simctl spawn "$UDID" "$WORK/smoke" "$WORK/script.php" "$WORK/php.ini" x
cat "$OUT"
