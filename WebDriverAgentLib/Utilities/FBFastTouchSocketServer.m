/**
 * Copyright (c) 2015-present, Facebook, Inc.
 * All rights reserved.
 *
 * This source code is licensed under the BSD-style license found in the
 * LICENSE file in the root directory of this source tree.
 */

#import "FBFastTouchSocketServer.h"

#import <Network/Network.h>
#import <TargetConditionals.h>

#import "FBLogger.h"
#import "XCPointerEventPath.h"
#import "XCSynthesizedEventRecord.h"
#import "XCUIDevice.h"

const uint16_t FBFastTouchDefaultPort = 8102;

static const NSUInteger FBFastTouchPacketSize = 12;
static const uint16_t FBFastTouchDefaultTapDurationMs = 20;
static const NSTimeInterval FBFastTouchSynthesizeTimeoutSec = 2.0;

typedef struct __attribute__((packed)) {
  uint8_t opcode;
  uint8_t fingerId;
  uint16_t durationMs;
  float x;
  float y;
} FBFastTouchPacket;

_Static_assert(sizeof(FBFastTouchPacket) == 12, "FBFastTouchPacket must be 12 bytes");

@interface FBFastTouchSocketServer ()

@property (nonatomic, readonly) dispatch_queue_t touchQueue;
@property (nonatomic, readonly) NSMapTable<id, NSMutableData *> *clientBuffers;
@property (nonatomic, readonly) NSMutableDictionary<NSNumber *, NSValue *> *activeFingers;
@property (atomic, assign) BOOL isRunning;

@end

@implementation FBFastTouchSocketServer

- (instancetype)init
{
  if ((self = [super init])) {
    dispatch_queue_attr_t attrs = dispatch_queue_attr_make_with_qos_class(
      DISPATCH_QUEUE_SERIAL,
      QOS_CLASS_USER_INTERACTIVE,
      0
    );
    _touchQueue = dispatch_queue_create("com.facebook.WebDriverAgent.fastTouchQueue", attrs);
    _clientBuffers = [NSMapTable mapTableWithKeyOptions:(NSPointerFunctionsOptions)(NSMapTableObjectPointerPersonality | NSMapTableStrongMemory)
                                            valueOptions:(NSPointerFunctionsOptions)NSMapTableStrongMemory];
    _activeFingers = [NSMutableDictionary dictionary];
    _isRunning = YES;
  }
  return self;
}

- (void)stopServer
{
  self.isRunning = NO;
  @synchronized (self.clientBuffers) {
    [self.clientBuffers removeAllObjects];
  }
  dispatch_async(self.touchQueue, ^{
    [self releaseAllActiveFingers];
  });
}

#pragma mark - FBTCPSocketDelegate

- (void)didClientConnect:(nw_connection_t)newClient
{
  if (!self.isRunning) {
    nw_connection_cancel(newClient);
    return;
  }
  @synchronized (self.clientBuffers) {
    [self.clientBuffers setObject:[NSMutableData dataWithCapacity:FBFastTouchPacketSize * 8]
                           forKey:newClient];
  }
  [FBLogger log:@"FastTouch client connected"];
}

- (void)client:(nw_connection_t)client didReceiveData:(NSData *)data
{
  if (!self.isRunning || 0 == data.length) {
    return;
  }

  NSMutableArray<NSData *> *packets = [NSMutableArray array];
  @synchronized (self.clientBuffers) {
    NSMutableData *buffer = [self.clientBuffers objectForKey:client];
    if (nil == buffer) {
      buffer = [NSMutableData dataWithCapacity:data.length];
      [self.clientBuffers setObject:buffer forKey:client];
    }
    [buffer appendData:data];

    NSUInteger offset = 0;
    const uint8_t *bytes = (const uint8_t *)buffer.bytes;
    while (buffer.length - offset >= FBFastTouchPacketSize) {
      [packets addObject:[NSData dataWithBytes:(bytes + offset) length:FBFastTouchPacketSize]];
      offset += FBFastTouchPacketSize;
    }
    if (offset > 0) {
      [buffer replaceBytesInRange:NSMakeRange(0, offset) withBytes:NULL length:0];
    }
  }

  if (0 == packets.count) {
    return;
  }

  __weak typeof(self) weakSelf = self;
  dispatch_async(self.touchQueue, ^{
    __strong typeof(weakSelf) strongSelf = weakSelf;
    if (nil == strongSelf || !strongSelf.isRunning) {
      return;
    }
    for (NSData *packetData in packets) {
      FBFastTouchPacket packet;
      [packetData getBytes:&packet length:sizeof(packet)];
      [strongSelf handlePacket:packet];
    }
  });
}

- (void)didClientDisconnect:(nw_connection_t)client
{
  @synchronized (self.clientBuffers) {
    [self.clientBuffers removeObjectForKey:client];
  }
  nw_connection_cancel(client);
  __weak typeof(self) weakSelf = self;
  dispatch_async(self.touchQueue, ^{
    [weakSelf releaseAllActiveFingers];
  });
  [FBLogger log:@"FastTouch client disconnected"];
}

#pragma mark - Touch Synthesis

- (void)handlePacket:(FBFastTouchPacket)packet
{
#if !TARGET_OS_TV && !TARGET_OS_WATCH
  CGPoint point = CGPointMake((CGFloat)packet.x, (CGFloat)packet.y);
  NSNumber *fingerKey = @(packet.fingerId);

  if (FBFastTouchOpcodeDown == packet.opcode) {
    self.activeFingers[fingerKey] = [NSValue valueWithCGPoint:point];
    XCPointerEventPath *path = [[XCPointerEventPath alloc] initForTouchAtPoint:point offset:0.0];
    path.index = (unsigned long long)packet.fingerId + 1;
    XCSynthesizedEventRecord *record = [self eventRecordWithName:@"FastTouchDown"];
    record.beginsPersistentState = YES;
    record.endsPersistentState = NO;
    [record addPointerEventPath:path];
    [self synthesizeEventRecord:record];
  } else if (FBFastTouchOpcodeMove == packet.opcode) {
    NSValue *previousValue = self.activeFingers[fingerKey];
    CGPoint startPoint = previousValue ? previousValue.CGPointValue : point;
    self.activeFingers[fingerKey] = [NSValue valueWithCGPoint:point];

    XCPointerEventPath *path = [[XCPointerEventPath alloc] initForTouchAtPoint:startPoint offset:0.0];
    path.index = (unsigned long long)packet.fingerId + 1;
    [path moveToPoint:point atOffset:0.001];

    XCSynthesizedEventRecord *record = [self eventRecordWithName:@"FastTouchMove"];
    record.beginsPersistentState = (nil == previousValue);
    record.endsPersistentState = NO;
    [record addPointerEventPath:path];
    [self synthesizeEventRecord:record];
  } else if (FBFastTouchOpcodeUp == packet.opcode) {
    NSValue *previousValue = self.activeFingers[fingerKey];
    CGPoint startPoint = previousValue ? previousValue.CGPointValue : point;
    [self.activeFingers removeObjectForKey:fingerKey];

    XCPointerEventPath *path = [[XCPointerEventPath alloc] initForTouchAtPoint:startPoint offset:0.0];
    path.index = (unsigned long long)packet.fingerId + 1;
    [path liftUpAtOffset:0.001];

    XCSynthesizedEventRecord *record = [self eventRecordWithName:@"FastTouchUp"];
    record.beginsPersistentState = NO;
    record.endsPersistentState = (0 == self.activeFingers.count);
    [record addPointerEventPath:path];
    [self synthesizeEventRecord:record];
  } else if (FBFastTouchOpcodeTap == packet.opcode) {
    uint16_t durationMs = packet.durationMs > 0 ? packet.durationMs : FBFastTouchDefaultTapDurationMs;
    NSTimeInterval holdSeconds = (NSTimeInterval)durationMs / 1000.0;

    XCPointerEventPath *path = [[XCPointerEventPath alloc] initForTouchAtPoint:point offset:0.0];
    path.index = (unsigned long long)packet.fingerId + 1;
    [path liftUpAtOffset:holdSeconds];

    XCSynthesizedEventRecord *record = [self eventRecordWithName:@"FastTouchTap"];
    [record addPointerEventPath:path];
    [self synthesizeEventRecord:record];
  } else {
    [FBLogger logFmt:@"FastTouch received unknown opcode: %u", (unsigned int)packet.opcode];
  }
#else
  (void)packet;
#endif
}

- (void)releaseAllActiveFingers
{
#if !TARGET_OS_TV && !TARGET_OS_WATCH
  if (0 == self.activeFingers.count) {
    return;
  }
  XCSynthesizedEventRecord *record = [self eventRecordWithName:@"FastTouchCleanup"];
  record.beginsPersistentState = NO;
  record.endsPersistentState = YES;
  for (NSNumber *fingerKey in self.activeFingers) {
    CGPoint point = self.activeFingers[fingerKey].CGPointValue;
    XCPointerEventPath *path = [[XCPointerEventPath alloc] initForTouchAtPoint:point offset:0.0];
    path.index = fingerKey.unsignedLongLongValue + 1;
    [path liftUpAtOffset:0.001];
    [record addPointerEventPath:path];
  }
  [self.activeFingers removeAllObjects];
  [self synthesizeEventRecord:record];
#endif
}

#if !TARGET_OS_TV && !TARGET_OS_WATCH
- (XCSynthesizedEventRecord *)eventRecordWithName:(NSString *)name
{
  return [[XCSynthesizedEventRecord alloc] initWithName:name
                                   interfaceOrientation:UIInterfaceOrientationPortrait];
}

- (void)synthesizeEventRecord:(XCSynthesizedEventRecord *)record
{
  dispatch_semaphore_t semaphore = dispatch_semaphore_create(0);
  [[XCUIDevice.sharedDevice eventSynthesizer] synthesizeEvent:record completion:(id)^(BOOL result, NSError *invokeError) {
    if (nil != invokeError) {
      [FBLogger logFmt:@"FastTouch synthesizeEvent failed: %@", invokeError.localizedDescription];
    }
    dispatch_semaphore_signal(semaphore);
  }];
  dispatch_time_t timeout = dispatch_time(DISPATCH_TIME_NOW, (int64_t)(FBFastTouchSynthesizeTimeoutSec * NSEC_PER_SEC));
  dispatch_semaphore_wait(semaphore, timeout);
}
#endif

@end
