// C interface of the Rust library built from macos/runtime (lib.rs). See that file for details.
#pragma once
#include <stddef.h>
#include <stdint.h>

int32_t visor_mac_start(const uint8_t *server, size_t length);
void visor_mac_stop(void);
void visor_mac_reconnect(void);
intptr_t visor_mac_snapshot(uint8_t *output, size_t capacity);
intptr_t visor_mac_take_log(uint8_t *output, size_t capacity);
intptr_t visor_mac_local(int32_t operation, uint8_t *output, size_t capacity);
