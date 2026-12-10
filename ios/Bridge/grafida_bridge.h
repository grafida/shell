/*
 * Copyright (c) 2026 Nicholas K. Dionysopoulos. MIT; see LICENSE.
 */

#ifndef GRAFIDA_BRIDGE_H
#define GRAFIDA_BRIDGE_H

/*
 * Runs `script_path` in the embed SAPI with `ini_path` as php.ini. Blocks until the script ends and returns its exit
 * status (EG(exit_status)); -1 if PHP could not start. The three fds become the streams grafida_bridge_streams()
 * returns (input, output, log); pass -1 for all three when the script does not use the bridge (no bridge). PHP owns the
 * fds from then on (it closes them when the script ends). argv[0] should be the script path. Call it on a thread
 * with a 16 MiB stack, at most once per process (the guard can be lifted with grafida_php_allow_rerun); the fds are closed even when it
 * refuses.
 *
 * Only grafida_bridge.c includes PHP's headers; this file is what Swift sees.
 */
int grafida_php_run(const char *ini_path, const char *script_path, int input_fd, int output_fd, int log_fd,
                    int argc, char **argv);

/*
 * Lifts the once-per-process guard (default: off). Only restart probes and tests use it: a second run in the same process
 * is not guaranteed to be clean.
 */
void grafida_php_allow_rerun(int allowed);

#endif
