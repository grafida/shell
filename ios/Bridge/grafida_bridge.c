/*
 * Copyright (c) 2026 Nicholas K. Dionysopoulos. MIT; see LICENSE.
 *
 * The embedded PHP's module `grafida_bridge` (grafida_bridge_streams() and friends) and the function that runs a
 * script in the embedded PHP.
 */

#include "grafida_bridge.h"

#include "php.h"
#include "php_main.h"
#include "php_ini.h"
#include "php_embed.h"
#include "zend_exceptions.h"
#include "zend_smart_str.h"
#include "ext/standard/info.h"
#include "main/php_streams.h"
#include "main/streams/php_stream_plain_wrapper.h"
#include "ext/spl/spl_exceptions.h"

#include <CoreFoundation/CoreFoundation.h>
#include <Security/Security.h>
#include <string.h>
#include <stdlib.h>
#include <unistd.h>

/* ---------------------------------------------------------------------------------------------------------------- */
/* Streams                                                                                                          */
/* ---------------------------------------------------------------------------------------------------------------- */

static int g_input_fd = -1;
static int g_output_fd = -1;
static int g_log_fd = -1;
static bool g_streams_taken = false;

static php_stream *grafida_open_fd(int fd, const char *mode)
{
	php_stream *stream = php_stream_fopen_from_fd(fd, mode, NULL);

	if (stream != NULL) {
		/* Frames must not sit in a write buffer: plain streams write straight through, make it explicit. */
		php_stream_set_option(stream, PHP_STREAM_OPTION_WRITE_BUFFER, PHP_STREAM_BUFFER_NONE, NULL);
	}

	return stream;
}

ZEND_BEGIN_ARG_WITH_RETURN_TYPE_INFO_EX(arginfo_grafida_bridge_streams, 0, 0, IS_ARRAY, 0)
ZEND_END_ARG_INFO()

PHP_FUNCTION(grafida_bridge_streams)
{
	ZEND_PARSE_PARAMETERS_NONE();

	if (g_streams_taken) {
		zend_throw_exception(spl_ce_LogicException, "grafida_bridge_streams() was already called", 0);
		RETURN_THROWS();
	}

	if (g_input_fd < 0 || g_output_fd < 0 || g_log_fd < 0) {
		zend_throw_exception(spl_ce_RuntimeException, "grafida_bridge_streams: the host provided no streams", 0);
		RETURN_THROWS();
	}

	php_stream *in = grafida_open_fd(g_input_fd, "rb");
	php_stream *out = grafida_open_fd(g_output_fd, "wb");
	php_stream *log = grafida_open_fd(g_log_fd, "wb");

	/* The streams own the descriptors now (fopen_from_fd closes them with the stream). */
	g_streams_taken = true;
	g_input_fd = g_output_fd = g_log_fd = -1;

	if (in == NULL || out == NULL || log == NULL) {
		if (in != NULL) php_stream_close(in);
		if (out != NULL) php_stream_close(out);
		if (log != NULL) php_stream_close(log);
		zend_throw_exception(spl_ce_RuntimeException, "grafida_bridge_streams: cannot wrap the descriptors", 0);
		RETURN_THROWS();
	}

	zval zv;

	array_init_size(return_value, 3);
	php_stream_to_zval(in, &zv);
	add_next_index_zval(return_value, &zv);
	php_stream_to_zval(out, &zv);
	add_next_index_zval(return_value, &zv);
	php_stream_to_zval(log, &zv);
	add_next_index_zval(return_value, &zv);
}

/* ---------------------------------------------------------------------------------------------------------------- */
/* Keychain                                                                                                         */
/* ---------------------------------------------------------------------------------------------------------------- */

static void grafida_throw_status(const char *fn, OSStatus status)
{
	zend_throw_exception_ex(spl_ce_RuntimeException, (zend_long) status, "%s: OSStatus %d", fn, (int) status);
}

/* A new query dictionary identifying the item; the caller releases it. */
static CFMutableDictionaryRef grafida_query(const zend_string *service, const zend_string *account)
{
	CFMutableDictionaryRef query = CFDictionaryCreateMutable(kCFAllocatorDefault, 0, &kCFTypeDictionaryKeyCallBacks,
	                                                         &kCFTypeDictionaryValueCallBacks);
	CFStringRef s = CFStringCreateWithBytes(kCFAllocatorDefault, (const UInt8 *) ZSTR_VAL(service), (CFIndex) ZSTR_LEN(service),
	                                        kCFStringEncodingUTF8, false);
	CFStringRef a = CFStringCreateWithBytes(kCFAllocatorDefault, (const UInt8 *) ZSTR_VAL(account), (CFIndex) ZSTR_LEN(account),
	                                        kCFStringEncodingUTF8, false);

	if (query == NULL || s == NULL || a == NULL) {
		if (query != NULL) CFRelease(query);
		if (s != NULL) CFRelease(s);
		if (a != NULL) CFRelease(a);
		return NULL;
	}

	CFDictionarySetValue(query, kSecClass, kSecClassGenericPassword);
	CFDictionarySetValue(query, kSecAttrService, s);
	CFDictionarySetValue(query, kSecAttrAccount, a);
	/* Never synchronised through iCloud Keychain. */
	CFDictionarySetValue(query, kSecAttrSynchronizable, kCFBooleanFalse);
	CFRelease(s);
	CFRelease(a);

	return query;
}

ZEND_BEGIN_ARG_WITH_RETURN_TYPE_MASK_EX(arginfo_grafida_keychain_get, 0, 2, MAY_BE_STRING|MAY_BE_NULL)
	ZEND_ARG_TYPE_INFO(0, service, IS_STRING, 0)
	ZEND_ARG_TYPE_INFO(0, account, IS_STRING, 0)
ZEND_END_ARG_INFO()

PHP_FUNCTION(grafida_keychain_get)
{
	zend_string *service = NULL, *account = NULL;

	ZEND_PARSE_PARAMETERS_START(2, 2)
		Z_PARAM_STR(service)
		Z_PARAM_STR(account)
	ZEND_PARSE_PARAMETERS_END();

	CFMutableDictionaryRef query = grafida_query(service, account);

	if (query == NULL) {
		grafida_throw_status("grafida_keychain_get", errSecAllocate);
		RETURN_THROWS();
	}

	CFDictionarySetValue(query, kSecReturnData, kCFBooleanTrue);
	CFDictionarySetValue(query, kSecMatchLimit, kSecMatchLimitOne);

	CFTypeRef result = NULL;
	OSStatus status = SecItemCopyMatching(query, &result);

	CFRelease(query);

	if (status == errSecItemNotFound) {
		RETURN_NULL();
	}

	if (status != errSecSuccess || result == NULL || CFGetTypeID(result) != CFDataGetTypeID()) {
		if (result != NULL) CFRelease(result);
		grafida_throw_status("grafida_keychain_get", status != errSecSuccess ? status : errSecDecode);
		RETURN_THROWS();
	}

	CFDataRef data = (CFDataRef) result;
	CFIndex length = CFDataGetLength(data);

	RETVAL_STRINGL((const char *) CFDataGetBytePtr(data), (size_t) length);

	/* CFData offers no way to wipe its bytes in place except through the mutable pointer of a copy we do not hold;
	 * the data is released at once, and the PHP-side copy is the one the caller owns. */
	CFRelease(data);
}

ZEND_BEGIN_ARG_WITH_RETURN_TYPE_INFO_EX(arginfo_grafida_keychain_has, 0, 2, _IS_BOOL, 0)
	ZEND_ARG_TYPE_INFO(0, service, IS_STRING, 0)
	ZEND_ARG_TYPE_INFO(0, account, IS_STRING, 0)
ZEND_END_ARG_INFO()

PHP_FUNCTION(grafida_keychain_has)
{
	zend_string *service = NULL, *account = NULL;

	ZEND_PARSE_PARAMETERS_START(2, 2)
		Z_PARAM_STR(service)
		Z_PARAM_STR(account)
	ZEND_PARSE_PARAMETERS_END();

	CFMutableDictionaryRef query = grafida_query(service, account);

	if (query == NULL) {
		grafida_throw_status("grafida_keychain_has", errSecAllocate);
		RETURN_THROWS();
	}

	/* No kSecReturnData: only the existence is asked, the secret is never fetched. */
	CFDictionarySetValue(query, kSecMatchLimit, kSecMatchLimitOne);

	OSStatus status = SecItemCopyMatching(query, NULL);

	CFRelease(query);

	if (status == errSecSuccess) {
		RETURN_TRUE;
	}

	if (status == errSecItemNotFound) {
		RETURN_FALSE;
	}

	grafida_throw_status("grafida_keychain_has", status);
	RETURN_THROWS();
}

ZEND_BEGIN_ARG_WITH_RETURN_TYPE_INFO_EX(arginfo_grafida_keychain_set, 0, 3, IS_VOID, 0)
	ZEND_ARG_TYPE_INFO(0, service, IS_STRING, 0)
	ZEND_ARG_TYPE_INFO(0, account, IS_STRING, 0)
	ZEND_ARG_TYPE_INFO(0, secret, IS_STRING, 0)
ZEND_END_ARG_INFO()

PHP_FUNCTION(grafida_keychain_set)
{
	zend_string *service = NULL, *account = NULL, *secret = NULL;

	ZEND_PARSE_PARAMETERS_START(3, 3)
		Z_PARAM_STR(service)
		Z_PARAM_STR(account)
		Z_PARAM_STR(secret)
	ZEND_PARSE_PARAMETERS_END();

	CFMutableDictionaryRef query = grafida_query(service, account);

	if (query == NULL) {
		grafida_throw_status("grafida_keychain_set", errSecAllocate);
		RETURN_THROWS();
	}

	/* The secret goes into a mutable CFData we can wipe afterwards. */
	CFMutableDataRef data = CFDataCreateMutable(kCFAllocatorDefault, (CFIndex) ZSTR_LEN(secret));

	if (data == NULL) {
		CFRelease(query);
		grafida_throw_status("grafida_keychain_set", errSecAllocate);
		RETURN_THROWS();
	}

	CFDataAppendBytes(data, (const UInt8 *) ZSTR_VAL(secret), (CFIndex) ZSTR_LEN(secret));

	CFMutableDictionaryRef update = CFDictionaryCreateMutable(kCFAllocatorDefault, 0, &kCFTypeDictionaryKeyCallBacks,
	                                                          &kCFTypeDictionaryValueCallBacks);
	CFDictionarySetValue(update, kSecValueData, data);
	CFDictionarySetValue(update, kSecAttrAccessible, kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly);

	OSStatus status = SecItemUpdate(query, update);

	if (status == errSecItemNotFound) {
		CFDictionarySetValue(query, kSecValueData, data);
		CFDictionarySetValue(query, kSecAttrAccessible, kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly);
		status = SecItemAdd(query, NULL);
	}

	/* Wipe the secret's bytes held by the CFData before releasing it. */
	memset_s(CFDataGetMutableBytePtr(data), (rsize_t) CFDataGetLength(data), 0, (rsize_t) CFDataGetLength(data));
	CFRelease(data);
	CFRelease(update);
	CFRelease(query);

	if (status != errSecSuccess) {
		grafida_throw_status("grafida_keychain_set", status);
		RETURN_THROWS();
	}
}

ZEND_BEGIN_ARG_WITH_RETURN_TYPE_INFO_EX(arginfo_grafida_keychain_delete, 0, 2, IS_VOID, 0)
	ZEND_ARG_TYPE_INFO(0, service, IS_STRING, 0)
	ZEND_ARG_TYPE_INFO(0, account, IS_STRING, 0)
ZEND_END_ARG_INFO()

PHP_FUNCTION(grafida_keychain_delete)
{
	zend_string *service = NULL, *account = NULL;

	ZEND_PARSE_PARAMETERS_START(2, 2)
		Z_PARAM_STR(service)
		Z_PARAM_STR(account)
	ZEND_PARSE_PARAMETERS_END();

	CFMutableDictionaryRef query = grafida_query(service, account);

	if (query == NULL) {
		grafida_throw_status("grafida_keychain_delete", errSecAllocate);
		RETURN_THROWS();
	}

	OSStatus status = SecItemDelete(query);

	CFRelease(query);

	if (status != errSecSuccess && status != errSecItemNotFound) {
		grafida_throw_status("grafida_keychain_delete", status);
		RETURN_THROWS();
	}
}

/* ---------------------------------------------------------------------------------------------------------------- */
/* Module and runner                                                                                                */
/* ---------------------------------------------------------------------------------------------------------------- */

static const zend_function_entry grafida_bridge_functions[] = {
	PHP_FE(grafida_bridge_streams, arginfo_grafida_bridge_streams)
	PHP_FE(grafida_keychain_get, arginfo_grafida_keychain_get)
	PHP_FE(grafida_keychain_has, arginfo_grafida_keychain_has)
	PHP_FE(grafida_keychain_set, arginfo_grafida_keychain_set)
	PHP_FE(grafida_keychain_delete, arginfo_grafida_keychain_delete)
	PHP_FE_END
};

static zend_module_entry grafida_bridge_module_entry = {
	STANDARD_MODULE_HEADER,
	"grafida_bridge",
	grafida_bridge_functions,
	NULL, NULL, NULL, NULL, NULL,
	"1.0",
	STANDARD_MODULE_PROPERTIES
};

/* php_embed_init() calls php_embed_module.startup(); the stock one passes no additional module. */
static int grafida_embed_startup(sapi_module_struct *sapi_module)
{
	return php_module_startup(sapi_module, &grafida_bridge_module_entry);
}

static bool g_ran = false;
static bool g_rerun_allowed = false;

void grafida_php_allow_rerun(int allowed)
{
	g_rerun_allowed = allowed != 0;
}

static void grafida_close_fds(int input_fd, int output_fd, int log_fd)
{
	if (input_fd >= 0) close(input_fd);
	if (output_fd >= 0) close(output_fd);
	if (log_fd >= 0) close(log_fd);
}

int grafida_php_run(const char *ini_path, const char *script_path, int input_fd, int output_fd, int log_fd,
                    int argc, char **argv)
{
	if ((g_ran && !g_rerun_allowed) || ini_path == NULL || script_path == NULL || access(script_path, R_OK) != 0) {
		/* Ownership of the descriptors passed to the caller of this function even when it refuses to run. */
		grafida_close_fds(input_fd, output_fd, log_fd);

		return -1;
	}

	g_ran = true;
	g_input_fd = input_fd;
	g_output_fd = output_fd;
	g_log_fd = log_fd;
	g_streams_taken = false;

	php_embed_module.php_ini_path_override = (char *) ini_path;
	php_embed_module.startup = grafida_embed_startup;

	if (php_embed_init(argc, argv) == FAILURE) {
		grafida_close_fds(g_input_fd, g_output_fd, g_log_fd);
		g_input_fd = g_output_fd = g_log_fd = -1;

		return -1;
	}

	int status = 0;

	zend_first_try {
		zend_file_handle file_handle;

		zend_stream_init_filename(&file_handle, script_path);
		file_handle.primary_script = true;

		/* The return value is FALSE after exit() (it unwinds with an exception), as in php-cli: ignore it, and take the
		 * status PHP recorded (exit(N), 255 after an uncaught exception or a fatal error). */
		php_execute_script(&file_handle);
		status = EG(exit_status);

		zend_destroy_file_handle(&file_handle);
	} zend_catch {
		status = EG(exit_status) != 0 ? EG(exit_status) : 255;
	} zend_end_try();

	php_embed_shutdown();

	/* The fds are normally closed with their streams; close any the script never took. */
	if (g_input_fd >= 0) close(g_input_fd);
	if (g_output_fd >= 0) close(g_output_fd);
	if (g_log_fd >= 0) close(g_log_fd);
	g_input_fd = g_output_fd = g_log_fd = -1;

	return status;
}
