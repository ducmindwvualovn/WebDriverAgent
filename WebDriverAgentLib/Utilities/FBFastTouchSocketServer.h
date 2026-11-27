/**
 * Copyright (c) 2015-present, Facebook, Inc.
 * All rights reserved.
 *
 * This source code is licensed under the BSD-style license found in the
 * LICENSE file in the root directory of this source tree.
 */

#import "FBTCPSocket.h"

NS_ASSUME_NONNULL_BEGIN

extern const uint16_t FBFastTouchDefaultPort;

typedef NS_ENUM(uint8_t, FBFastTouchOpcode) {
  FBFastTouchOpcodeDown = 0x01,
  FBFastTouchOpcodeMove = 0x02,
  FBFastTouchOpcodeUp   = 0x03,
  FBFastTouchOpcodeTap  = 0x04,
};

/**
 * Binary TCP touch server listening on port 8102 (by default) for low-latency
 * real-time touch synthesis, bypassing HTTP/JSON overhead.
 *
 * Packet format (12 bytes, little-endian):
 *   Byte  0     : uint8_t  opcode   (1=down, 2=move, 3=up, 4=tap)
 *   Byte  1     : uint8_t  fingerId (0..255)
 *   Bytes 2..3  : uint16_t durationMs (optional hold duration in ms for tap; 0 = 20ms default)
 *   Bytes 4..7  : float    x        (screen coordinate X in points)
 *   Bytes 8..11 : float    y        (screen coordinate Y in points)
 */
@interface FBFastTouchSocketServer : NSObject <FBTCPSocketDelegate>

@property (nonatomic, weak, nullable) FBTCPSocket *socket;

- (instancetype)init;
- (void)stopServer;

@end

NS_ASSUME_NONNULL_END
