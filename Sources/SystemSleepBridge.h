/* IOMessage.h power macros (iokit_common_msg) do not import directly into Swift. */
#ifndef SYSTEM_SLEEP_BRIDGE_H
#define SYSTEM_SLEEP_BRIDGE_H

#include <stdint.h>
#include <IOKit/IOMessage.h>

static inline uint32_t driveEjectMsgCanSystemSleep(void) { return kIOMessageCanSystemSleep; }
static inline uint32_t driveEjectMsgSystemWillSleep(void) { return kIOMessageSystemWillSleep; }

#endif
