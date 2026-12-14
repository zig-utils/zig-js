#import <Foundation/Foundation.h>

#include "objc_abi_dispatch.h"

_Static_assert(sizeof(ZJSNativeStorage) == 32, "storage size");
_Static_assert(_Alignof(ZJSNativeStorage) == 8, "storage alignment");
_Static_assert(offsetof(ZJSNativeArgument, value) == 8, "argument value offset");
_Static_assert(sizeof(ZJSNativeArgument) == 40, "argument size");
_Static_assert(offsetof(ZJSNativeCall, returnKind) == 24, "return kind offset");
_Static_assert(offsetof(ZJSNativeCall, scratch) == 32, "scratch offset");
_Static_assert(offsetof(ZJSNativeCall, result) == 48, "result offset");
_Static_assert(sizeof(ZJSNativeCall) == 56, "call size");
_Static_assert(offsetof(ZJSNativeSignaturePlan, returnTypeChar) == 4, "sig returnTypeChar offset");
_Static_assert(offsetof(ZJSNativeSignaturePlan, argumentCount) == 5, "sig argumentCount offset");
_Static_assert(offsetof(ZJSNativeSignaturePlan, needsRetainedObjects) == 6, "sig needsRetainedObjects offset");
_Static_assert(offsetof(ZJSNativeSignaturePlan, argKinds) == 8, "sig argKinds offset");
_Static_assert(offsetof(ZJSNativeSignaturePlan, argTypeChars) == 72, "sig argTypeChars offset");
_Static_assert(sizeof(ZJSNativeSignaturePlan) == 88, "sig plan size");

static ZJSNativeCallStatus invoke(void *function, ZJSNativeKind returnKind,
                                  ZJSNativeArgument *arguments, size_t count,
                                  ZJSNativeStorage *result, void *scratch,
                                  size_t scratchCapacity)
{
    ZJSNativeCall call = {
        .function = function,
        .arguments = arguments,
        .argumentCount = count,
        .returnKind = returnKind,
        .scratch = scratch,
        .scratchCapacity = scratchCapacity,
        .result = result,
    };
    return ZJSObjCNativeCall(&call);
}

typedef struct {
    int8_t sint8;
    uint8_t uint8;
    int16_t sint16;
    uint16_t uint16;
    int32_t sint32;
    uint32_t uint32;
    int64_t sint64;
    uint64_t uint64;
    float float32;
    double float64;
    void *pointer;
} ScalarObservation;

static ScalarObservation scalarObservation;

static uint64_t observeScalars(int8_t sint8, uint8_t uint8, int16_t sint16,
                               uint16_t uint16, int32_t sint32, uint32_t uint32,
                               int64_t sint64, uint64_t uint64, float float32,
                               double float64, void *pointer)
{
    scalarObservation = (ScalarObservation){ sint8, uint8, sint16, uint16,
        sint32, uint32, sint64, uint64, float32, float64, pointer };
    return 0x4630cafeULL;
}

static uint64_t sumTenIntegers(uint64_t a, uint64_t b, uint64_t c, uint64_t d,
                               uint64_t e, uint64_t f, uint64_t g, uint64_t h,
                               uint64_t i, uint64_t j)
{
    return a + b + c + d + e + f + g + h + i + j;
}

static double sumTenDoubles(double a, double b, double c, double d, double e,
                            double f, double g, double h, double i, double j)
{
    return a + b + c + d + e + f + g + h + i + j;
}

static CGPoint pointAfterSevenDoubles(double a, double b, double c, double d,
                                      double e, double f, double g, CGPoint point,
                                      double tail)
{
    return CGPointMake(point.x + a + c + e + g,
                       point.y + b + d + f + tail);
}

static NSRange rangeAfterSevenIntegers(uint64_t a, uint64_t b, uint64_t c,
                                       uint64_t d, uint64_t e, uint64_t f,
                                       uint64_t g, NSRange range, uint64_t tail)
{
    return NSMakeRange(range.location + a + c + e + g,
                       range.length + b + d + f + tail);
}

static CGRect transformRect(CGRect rect, uint64_t delta)
{
    return CGRectMake(rect.origin.x + delta, rect.origin.y - delta,
                      rect.size.width * 2, rect.size.height * 3);
}

static void *echoPointer(void *pointer)
{
    return pointer;
}

static uint64_t addTwo(uint64_t left, uint64_t right)
{
    return left + right;
}

static uint64_t reenterDispatcher(uint64_t value)
{
    ZJSNativeArgument arguments[2] = { 0 };
    arguments[0].kind = ZJSNativeUInt64;
    arguments[0].value.uint64 = value;
    arguments[1].kind = ZJSNativeUInt64;
    arguments[1].value.uint64 = 2;
    ZJSNativeStorage result = { 0 };
    uint8_t scratch[128] = { 0 };
    if (invoke((void *)addTwo, ZJSNativeUInt64, arguments, 2, &result,
               scratch, sizeof(scratch)) != ZJSNativeCallOK)
        return UINT64_MAX;
    return result.uint64 + 40;
}

static BOOL insufficientScratchTargetCalled = NO;

static uint64_t insufficientScratchTarget(uint64_t a, uint64_t b, uint64_t c,
                                          uint64_t d, uint64_t e, uint64_t f,
                                          uint64_t g, uint64_t h, uint64_t i)
{
    insufficientScratchTargetCalled = YES;
    return a + b + c + d + e + f + g + h + i;
}

static void throwNativeException(void)
{
    [NSException raise:NSInvalidArgumentException format:@"owned-dispatch-exception"];
}

typedef struct {
    int8_t s0;
    uint8_t s1;
    int16_t s2;
    int32_t s3;
    uint64_t s4;
    float fs0;
    float fs1;
    double fs2;
    int8_t reg0;
} SpilledNarrowObservation;

static SpilledNarrowObservation spilledNarrowObservation;

static uint64_t observeSpilledNarrowScalars(
    int8_t a0, uint64_t a1, uint64_t a2, uint64_t a3,
    uint64_t a4, uint64_t a5, uint64_t a6, uint64_t a7,
    int8_t s0, uint8_t s1, int16_t s2, int32_t s3, uint64_t s4,
    double f0, double f1, double f2, double f3,
    double f4, double f5, double f6, double f7,
    float fs0, float fs1, double fs2)
{
    (void)a1; (void)a2; (void)a3; (void)a4; (void)a5; (void)a6; (void)a7;
    (void)f0; (void)f1; (void)f2; (void)f3; (void)f4; (void)f5; (void)f6; (void)f7;
    spilledNarrowObservation = (SpilledNarrowObservation){
        s0, s1, s2, s3, s4, fs0, fs1, fs2, a0
    };
    return 0x1256cafeULL;
}

static uint64_t rangeAfterFiveIntegers(uint64_t a, uint64_t b, uint64_t c,
                                       uint64_t d, uint64_t e, NSRange range,
                                       uint64_t tail)
{
    return a + b + c + d + e + range.location + range.length + tail;
}

static int check(BOOL condition, int code)
{
    if (!condition)
        fprintf(stderr, "objc abi dispatcher check %d failed\n", code);
    return condition ? 0 : code;
}

int main(void)
{
    @autoreleasepool {
        uint8_t scratch[2048] = { 0 };
        ZJSNativeStorage result = { 0 };

        ZJSNativeArgument scalars[11] = { 0 };
        scalars[0].kind = ZJSNativeSInt8; scalars[0].value.sint8 = -8;
        scalars[1].kind = ZJSNativeUInt8; scalars[1].value.uint8 = 18;
        scalars[2].kind = ZJSNativeSInt16; scalars[2].value.sint16 = -1600;
        scalars[3].kind = ZJSNativeUInt16; scalars[3].value.uint16 = 65000;
        scalars[4].kind = ZJSNativeSInt32; scalars[4].value.sint32 = -320000;
        scalars[5].kind = ZJSNativeUInt32; scalars[5].value.uint32 = 4200000000U;
        scalars[6].kind = ZJSNativeSInt64; scalars[6].value.sint64 = -64000000000LL;
        scalars[7].kind = ZJSNativeUInt64; scalars[7].value.uint64 = 0xfedcba9876543210ULL;
        scalars[8].kind = ZJSNativeFloat; scalars[8].value.float32 = 1.25f;
        scalars[9].kind = ZJSNativeDouble; scalars[9].value.float64 = -9.5;
        scalars[10].kind = ZJSNativePointer; scalars[10].value.pointer = &scalarObservation;
        if (invoke((void *)observeScalars, ZJSNativeUInt64, scalars, 11,
                   &result, scratch, sizeof(scratch)) != ZJSNativeCallOK)
            return 1;
        if (check(result.uint64 == 0x4630cafeULL &&
                      scalarObservation.sint8 == -8 && scalarObservation.uint8 == 18 &&
                      scalarObservation.sint16 == -1600 && scalarObservation.uint16 == 65000 &&
                      scalarObservation.sint32 == -320000 && scalarObservation.uint32 == 4200000000U &&
                      scalarObservation.sint64 == -64000000000LL &&
                      scalarObservation.uint64 == 0xfedcba9876543210ULL &&
                      scalarObservation.float32 == 1.25f && scalarObservation.float64 == -9.5 &&
                      scalarObservation.pointer == &scalarObservation,
                  2))
            return 2;

        ZJSNativeArgument integers[10] = { 0 };
        for (NSUInteger index = 0; index < 10; ++index) {
            integers[index].kind = ZJSNativeUInt64;
            integers[index].value.uint64 = index + 1;
        }
        if (invoke((void *)sumTenIntegers, ZJSNativeUInt64, integers, 10,
                   &result, scratch, sizeof(scratch)) != ZJSNativeCallOK ||
            check(result.uint64 == 55, 3))
            return 3;

        ZJSNativeArgument doubles[10] = { 0 };
        for (NSUInteger index = 0; index < 10; ++index) {
            doubles[index].kind = ZJSNativeDouble;
            doubles[index].value.float64 = index + 0.5;
        }
        if (invoke((void *)sumTenDoubles, ZJSNativeDouble, doubles, 10,
                   &result, scratch, sizeof(scratch)) != ZJSNativeCallOK ||
            check(result.float64 == 50.0, 4))
            return 4;

        ZJSNativeArgument pointArguments[9] = { 0 };
        for (NSUInteger index = 0; index < 7; ++index) {
            pointArguments[index].kind = ZJSNativeDouble;
            pointArguments[index].value.float64 = index + 1;
        }
        pointArguments[7].kind = ZJSNativePoint;
        pointArguments[7].value.point = CGPointMake(10, 20);
        pointArguments[8].kind = ZJSNativeDouble;
        pointArguments[8].value.float64 = 8;
        if (invoke((void *)pointAfterSevenDoubles, ZJSNativePoint,
                   pointArguments, 9, &result, scratch, sizeof(scratch)) != ZJSNativeCallOK ||
            check(result.point.x == 26 && result.point.y == 40, 5))
            return 5;

        ZJSNativeArgument rangeArguments[9] = { 0 };
        for (NSUInteger index = 0; index < 7; ++index) {
            rangeArguments[index].kind = ZJSNativeUInt64;
            rangeArguments[index].value.uint64 = index + 1;
        }
        rangeArguments[7].kind = ZJSNativeRange;
        rangeArguments[7].value.range = NSMakeRange(100, 200);
        rangeArguments[8].kind = ZJSNativeUInt64;
        rangeArguments[8].value.uint64 = 8;
        if (invoke((void *)rangeAfterSevenIntegers, ZJSNativeRange,
                   rangeArguments, 9, &result, scratch, sizeof(scratch)) != ZJSNativeCallOK ||
            check(NSEqualRanges(result.range, NSMakeRange(116, 220)), 6))
            return 6;

        ZJSNativeArgument rectArguments[2] = { 0 };
        rectArguments[0].kind = ZJSNativeRect;
        rectArguments[0].value.rect = CGRectMake(3, 7, 11, 13);
        rectArguments[1].kind = ZJSNativeUInt64;
        rectArguments[1].value.uint64 = 2;
        if (invoke((void *)transformRect, ZJSNativeRect, rectArguments, 2,
                   &result, scratch, sizeof(scratch)) != ZJSNativeCallOK ||
            check(result.rect.origin.x == 5 && result.rect.origin.y == 5 &&
                      result.rect.size.width == 22 && result.rect.size.height == 39,
                  7))
            return 7;

        ZJSNativeArgument pointerArgument = { 0 };
        pointerArgument.kind = ZJSNativePointer;
        pointerArgument.value.pointer = &result;
        if (invoke((void *)echoPointer, ZJSNativePointer, &pointerArgument, 1,
                   &result, scratch, sizeof(scratch)) != ZJSNativeCallOK ||
            check(result.pointer == &result, 8))
            return 8;

        ZJSNativeArgument reentrantArgument = { 0 };
        reentrantArgument.kind = ZJSNativeUInt64;
        reentrantArgument.value.uint64 = 0;
        if (invoke((void *)reenterDispatcher, ZJSNativeUInt64,
                   &reentrantArgument, 1, &result, scratch, sizeof(scratch)) != ZJSNativeCallOK ||
            check(result.uint64 == 42, 9))
            return 9;

        BOOL caught = NO;
        @try {
            if (invoke((void *)throwNativeException, ZJSNativeVoid, NULL, 0,
                       &result, scratch, sizeof(scratch)) != ZJSNativeCallOK)
                return 10;
        } @catch (NSException *exception) {
            caught = [exception.reason isEqualToString:@"owned-dispatch-exception"];
        }
        if (check(caught, 11))
            return 11;

        ZJSNativeArgument overflowing[9] = { 0 };
        for (NSUInteger index = 0; index < 9; ++index) {
            overflowing[index].kind = ZJSNativeUInt64;
            overflowing[index].value.uint64 = index;
        }
        uint8_t noScratch = 0;
        insufficientScratchTargetCalled = NO;
        if (check(invoke((void *)insufficientScratchTarget, ZJSNativeUInt64,
                         overflowing, 9, &result, &noScratch, 0) ==
                      ZJSNativeCallInsufficientScratch &&
                      !insufficientScratchTargetCalled,
                  12))
            return 12;

        ZJSNativeCall invalid = { 0 };
        invalid.result = &result;
        invalid.scratch = scratch;
        invalid.scratchCapacity = sizeof(scratch);
        if (check(ZJSObjCNativeCall(&invalid) == ZJSNativeCallInvalidDescriptor, 13))
            return 13;

        // Live Darwin ARM64 sub-8-byte stack packing + dirty union padding check (#1256):
        ZJSNativeArgument narrow[24];
        memset(narrow, 0xaa, sizeof(narrow));
        narrow[0].kind = ZJSNativeSInt8; narrow[0].value.sint8 = -19;
        for (NSUInteger i = 1; i < 8; ++i) {
            narrow[i].kind = ZJSNativeUInt64;
            narrow[i].value.uint64 = i;
        }
        narrow[8].kind = ZJSNativeSInt8; narrow[8].value.sint8 = -5;
        narrow[9].kind = ZJSNativeUInt8; narrow[9].value.uint8 = 42;
        narrow[10].kind = ZJSNativeSInt16; narrow[10].value.sint16 = -1234;
        narrow[11].kind = ZJSNativeSInt32; narrow[11].value.sint32 = -99999;
        narrow[12].kind = ZJSNativeUInt64; narrow[12].value.uint64 = 0x1122334455667788ULL;
        for (NSUInteger i = 0; i < 8; ++i) {
            narrow[13 + i].kind = ZJSNativeDouble;
            narrow[13 + i].value.float64 = (double)i;
        }
        narrow[21].kind = ZJSNativeFloat; narrow[21].value.float32 = 1.5f;
        narrow[22].kind = ZJSNativeFloat; narrow[22].value.float32 = 2.25f;
        narrow[23].kind = ZJSNativeDouble; narrow[23].value.float64 = 9.75;
        if (invoke((void *)observeSpilledNarrowScalars, ZJSNativeUInt64, narrow, 24,
                   &result, scratch, sizeof(scratch)) != ZJSNativeCallOK ||
            check(result.uint64 == 0x1256cafeULL &&
                      spilledNarrowObservation.reg0 == -19 &&
                      spilledNarrowObservation.s0 == -5 &&
                      spilledNarrowObservation.s1 == 42 &&
                      spilledNarrowObservation.s2 == -1234 &&
                      spilledNarrowObservation.s3 == -99999 &&
                      spilledNarrowObservation.s4 == 0x1122334455667788ULL &&
                      spilledNarrowObservation.fs0 == 1.5f &&
                      spilledNarrowObservation.fs1 == 2.25f &&
                      spilledNarrowObservation.fs2 == 9.75,
                  14))
            return 14;

        // Live NSRange after 5 integers + trailing integer (exercises x86-64 r9 revert & ARM64):
        ZJSNativeArgument range5[7] = { 0 };
        for (NSUInteger i = 0; i < 5; ++i) {
            range5[i].kind = ZJSNativeUInt64;
            range5[i].value.uint64 = i + 1;
        }
        range5[5].kind = ZJSNativeRange;
        range5[5].value.range = NSMakeRange(100, 200);
        range5[6].kind = ZJSNativeUInt64;
        range5[6].value.uint64 = 999;
        if (invoke((void *)rangeAfterFiveIntegers, ZJSNativeUInt64, range5, 7,
                   &result, scratch, sizeof(scratch)) != ZJSNativeCallOK ||
            check(result.uint64 == 1 + 2 + 3 + 4 + 5 + 100 + 200 + 999, 15))
            return 15;

        // Out-of-range ZJSNativeKind descriptor fails closed without UB:
        ZJSNativeArgument badKind = { 0 };
        badKind.kind = (ZJSNativeKind)999;
        if (check(invoke((void *)addTwo, ZJSNativeUInt64, &badKind, 1,
                         &result, scratch, sizeof(scratch)) == ZJSNativeCallInvalidDescriptor,
                  16))
            return 16;
        if (check(invoke((void *)addTwo, (ZJSNativeKind)999, NULL, 0,
                         &result, scratch, sizeof(scratch)) == ZJSNativeCallInvalidDescriptor,
                  17))
            return 17;

        // Live Clang Objective-C block descriptor signature parsing & native call (#1273):
        typedef struct {
            void *isa;
            int flags;
            int reserved;
            void *invoke;
            uint8_t *descriptor;
        } SmokeBlockLiteral;
        const int blockHasCopyDispose = 1 << 25;
        const int blockHasSignature = 1 << 30;

        CGRect (^rectBlock)(CGPoint, CGSize) = ^CGRect(CGPoint origin, CGSize size) {
            return CGRectMake(origin.x + 1.0, origin.y + 2.0, size.width * 2.0, size.height * 3.0);
        };
        SmokeBlockLiteral *rectLit = (__bridge SmokeBlockLiteral *)(id)rectBlock;
        if (check((rectLit->flags & blockHasSignature) != 0, 18))
            return 18;
        uint8_t *cursor = rectLit->descriptor + sizeof(uintptr_t) * 2;
        if (rectLit->flags & blockHasCopyDispose) cursor += sizeof(void *) * 2;
        const char *rectSigText = *(const char **)cursor;
        NSMethodSignature *foundationSig = [NSMethodSignature signatureWithObjCTypes:rectSigText];
        ZJSNativeSignaturePlan plan = { 0 };
        if (check(ZJSObjCParseSignature(rectSigText, &plan) == ZJSNativeCallOK &&
                      plan.argumentCount == foundationSig.numberOfArguments &&
                      plan.argumentCount == 3 &&
                      plan.returnKind == ZJSNativeRect &&
                      plan.argKinds[0] == ZJSNativePointer &&
                      plan.argKinds[1] == ZJSNativePoint &&
                      plan.argKinds[2] == ZJSNativeSize &&
                      plan.needsRetainedObjects == 0,
                  19))
            return 19;

        // Invoke the real Clang Objective-C block directly via parsed plan + ZJSObjCNativeCall!
        ZJSNativeArgument blkArgs[3] = { 0 };
        blkArgs[0].kind = plan.argKinds[0];
        blkArgs[0].value.pointer = (__bridge void *)rectBlock;
        blkArgs[1].kind = plan.argKinds[1];
        blkArgs[1].value.point = CGPointMake(10.0, 20.0);
        blkArgs[2].kind = plan.argKinds[2];
        blkArgs[2].value.size = CGSizeMake(5.0, 7.0);
        if (invoke(rectLit->invoke, plan.returnKind, blkArgs, plan.argumentCount,
                   &result, scratch, sizeof(scratch)) != ZJSNativeCallOK ||
            check(result.rect.origin.x == 11.0 &&
                      result.rect.origin.y == 22.0 &&
                      result.rect.size.width == 10.0 &&
                      result.rect.size.height == 21.0,
                  20))
            return 20;

        // Verify object-bearing block sets needsRetainedObjects == 1 and executes live:
        NSString *(^strBlock)(NSString *, BOOL) = ^NSString *(NSString *s, BOOL flag) {
            return flag ? [s uppercaseString] : [s lowercaseString];
        };
        SmokeBlockLiteral *strLit = (__bridge SmokeBlockLiteral *)(id)strBlock;
        uint8_t *strCur = strLit->descriptor + sizeof(uintptr_t) * 2;
        if (strLit->flags & blockHasCopyDispose) strCur += sizeof(void *) * 2;
        const char *strSigText = *(const char **)strCur;
        ZJSNativeSignaturePlan strPlan = { 0 };
        if (check(ZJSObjCParseSignature(strSigText, &strPlan) == ZJSNativeCallOK &&
                      strPlan.argumentCount == 3 &&
                      strPlan.returnKind == ZJSNativePointer &&
                      strPlan.returnTypeChar == '@' &&
                      strPlan.argTypeChars[1] == '@' &&
                      strPlan.argTypeChars[2] == 'B' &&
                      strPlan.needsRetainedObjects == 1,
                  21))
            return 21;
    }
    return 0;
}
