const __root = @This();
pub const __builtin = @import("std").zig.c_translation.builtins;
pub const __helpers = @import("std").zig.c_translation.helpers;
pub extern fn android_get_application_target_sdk_version(...) c_int;
pub extern fn __system_property_get(__name: [*c]const u8, __value: [*c]u8) c_int;
pub extern fn atoi(__s: [*c]const u8) c_int;
pub fn android_get_device_api_level() callconv(.c) c_int {
    var value: [92]u8 = [1]u8{
        0,
    } ++ @as([91]u8, @splat(0));
    _ = &value;
    if (__system_property_get("ro.build.version.sdk", @ptrCast(@alignCast(&value))) < @as(c_int, 1)) return -@as(c_int, 1);
    var api_level: c_int = atoi(@ptrCast(@alignCast(&value)));
    _ = &api_level;
    return if (api_level > @as(c_int, 0)) api_level else -@as(c_int, 1);
}
pub const ptrdiff_t = c_long;
pub const wchar_t = c_uint;
pub const max_align_t = extern struct {
    __aro_max_align_ll: c_longlong = 0,
    __aro_max_align_ld: c_longdouble = 0,
};
pub const __int8_t = i8;
pub const __uint8_t = u8;
pub const __int16_t = c_short;
pub const __uint16_t = c_ushort;
pub const __int32_t = c_int;
pub const __uint32_t = c_uint;
pub const __int64_t = c_long;
pub const __uint64_t = c_ulong;
pub const __intptr_t = c_long;
pub const __uintptr_t = c_ulong;
pub const int_least8_t = i8;
pub const uint_least8_t = u8;
pub const int_least16_t = i16;
pub const uint_least16_t = u16;
pub const int_least32_t = i32;
pub const uint_least32_t = u32;
pub const int_least64_t = i64;
pub const uint_least64_t = u64;
pub const int_fast8_t = i8;
pub const uint_fast8_t = u8;
pub const int_fast64_t = i64;
pub const uint_fast64_t = u64;
pub const int_fast16_t = i64;
pub const uint_fast16_t = u64;
pub const int_fast32_t = i64;
pub const uint_fast32_t = u64;
pub const uintmax_t = u64;
pub const intmax_t = i64;
pub const __s8 = i8;
pub const __u8 = u8;
pub const __s16 = c_short;
pub const __u16 = c_ushort;
pub const __s32 = c_int;
pub const __u32 = c_uint;
pub const __s64 = c_longlong;
pub const __u64 = c_ulonglong;
pub const __kernel_fd_set = extern struct {
    fds_bits: [16]c_ulong = @import("std").mem.zeroes([16]c_ulong),
};
pub const __kernel_sighandler_t = ?*const fn (c_int) callconv(.c) void;
pub const __kernel_key_t = c_int;
pub const __kernel_mqd_t = c_int;
pub const __kernel_old_uid_t = c_ushort;
pub const __kernel_old_gid_t = c_ushort;
pub const __kernel_long_t = c_long;
pub const __kernel_ulong_t = c_ulong;
pub const __kernel_ino_t = __kernel_ulong_t;
pub const __kernel_mode_t = c_uint;
pub const __kernel_pid_t = c_int;
pub const __kernel_ipc_pid_t = c_int;
pub const __kernel_uid_t = c_uint;
pub const __kernel_gid_t = c_uint;
pub const __kernel_suseconds_t = __kernel_long_t;
pub const __kernel_daddr_t = c_int;
pub const __kernel_uid32_t = c_uint;
pub const __kernel_gid32_t = c_uint;
pub const __kernel_old_dev_t = c_uint;
pub const __kernel_size_t = __kernel_ulong_t;
pub const __kernel_ssize_t = __kernel_long_t;
pub const __kernel_ptrdiff_t = __kernel_long_t;
pub const __kernel_fsid_t = extern struct {
    val: [2]c_int = @import("std").mem.zeroes([2]c_int),
};
pub const __kernel_off_t = __kernel_long_t;
pub const __kernel_loff_t = c_longlong;
pub const __kernel_old_time_t = __kernel_long_t;
pub const __kernel_time_t = __kernel_long_t;
pub const __kernel_time64_t = c_longlong;
pub const __kernel_clock_t = __kernel_long_t;
pub const __kernel_timer_t = c_int;
pub const __kernel_clockid_t = c_int;
pub const __kernel_caddr_t = [*c]u8;
pub const __kernel_uid16_t = c_ushort;
pub const __kernel_gid16_t = c_ushort;
pub const __s128 = i128;
pub const __u128 = u128;
pub const __le16 = __u16;
pub const __be16 = __u16;
pub const __le32 = __u32;
pub const __be32 = __u32;
pub const __le64 = __u64;
pub const __be64 = __u64;
pub const __sum16 = __u16;
pub const __wsum = __u32;
pub const __poll_t = c_uint;
pub const pthread_attr_t = extern struct {
    flags: u32 = 0,
    stack_base: ?*anyopaque = null,
    stack_size: usize = 0,
    guard_size: usize = 0,
    sched_policy: i32 = 0,
    sched_priority: i32 = 0,
    __reserved: [16]u8 = @import("std").mem.zeroes([16]u8),
};
pub const pthread_barrier_t = extern struct {
    __private: [4]i64 = @import("std").mem.zeroes([4]i64),
};
pub const pthread_barrierattr_t = c_int;
pub const pthread_cond_t = extern struct {
    __private: [12]i32 = @import("std").mem.zeroes([12]i32),
};
pub const pthread_condattr_t = c_long;
pub const pthread_key_t = c_int;
pub const pthread_mutex_t = extern struct {
    __private: [10]i32 = @import("std").mem.zeroes([10]i32),
};
pub const pthread_mutexattr_t = c_long;
pub const pthread_once_t = c_int;
pub const pthread_rwlock_t = extern struct {
    __private: [14]i32 = @import("std").mem.zeroes([14]i32),
};
pub const pthread_rwlockattr_t = c_long;
pub const pthread_spinlock_t = extern struct {
    __private: i64 = 0,
};
pub const pthread_t = c_long;
pub const __gid_t = __kernel_gid32_t;
pub const gid_t = __gid_t;
pub const __uid_t = __kernel_uid32_t;
pub const uid_t = __uid_t;
pub const __pid_t = __kernel_pid_t;
pub const pid_t = __pid_t;
pub const __id_t = u32;
pub const id_t = __id_t;
pub const blkcnt_t = c_ulong;
pub const blksize_t = c_ulong;
pub const caddr_t = __kernel_caddr_t;
pub const clock_t = __kernel_clock_t;
pub const __clockid_t = __kernel_clockid_t;
pub const clockid_t = __clockid_t;
pub const daddr_t = __kernel_daddr_t;
pub const fsblkcnt_t = c_ulong;
pub const fsfilcnt_t = c_ulong;
pub const __mode_t = __kernel_mode_t;
pub const mode_t = __mode_t;
pub const __key_t = __kernel_key_t;
pub const key_t = __key_t;
pub const __ino_t = __kernel_ino_t;
pub const ino_t = __ino_t;
pub const ino64_t = u64;
pub const __nlink_t = u32;
pub const nlink_t = __nlink_t;
pub const __timer_t = ?*anyopaque;
pub const timer_t = __timer_t;
pub const __suseconds_t = __kernel_suseconds_t;
pub const suseconds_t = __suseconds_t;
pub const __useconds_t = u32;
pub const useconds_t = __useconds_t;
pub const dev_t = u64;
pub const __time_t = __kernel_time_t;
pub const time_t = __time_t;
pub const off_t = i64;
pub const loff_t = off_t;
pub const off64_t = loff_t;
pub const __socklen_t = u32;
pub const socklen_t = __socklen_t;
pub const struct___va_list_1 = extern struct {
    unnamed_0: ?*anyopaque = null,
    unnamed_1: ?*anyopaque = null,
    unnamed_2: ?*anyopaque = null,
    unnamed_3: c_int = 0,
    unnamed_4: c_int = 0,
};
pub const __builtin_va_list = struct___va_list_1;
pub const __va_list = __builtin_va_list;
pub const uint_t = c_uint;
pub const uint = c_uint;
pub const u_char = u8;
pub const u_short = c_ushort;
pub const u_int = c_uint;
pub const u_long = c_ulong;
pub const u_int32_t = u32;
pub const u_int16_t = u16;
pub const u_int8_t = u8;
pub const u_int64_t = u64;
pub const va_list = __builtin_va_list;
pub const __gnuc_va_list = __builtin_va_list;
pub const jboolean = u8;
pub const jbyte = i8;
pub const jchar = u16;
pub const jshort = i16;
pub const jint = i32;
pub const jlong = i64;
pub const jfloat = f32;
pub const jdouble = f64;
pub const jsize = jint;
pub const jobject = ?*anyopaque;
pub const jclass = jobject;
pub const jstring = jobject;
pub const jarray = jobject;
pub const jobjectArray = jarray;
pub const jbooleanArray = jarray;
pub const jbyteArray = jarray;
pub const jcharArray = jarray;
pub const jshortArray = jarray;
pub const jintArray = jarray;
pub const jlongArray = jarray;
pub const jfloatArray = jarray;
pub const jdoubleArray = jarray;
pub const jthrowable = jobject;
pub const jweak = jobject;
pub const struct__jfieldID = opaque {};
pub const jfieldID = ?*struct__jfieldID;
pub const struct__jmethodID = opaque {};
pub const jmethodID = ?*struct__jmethodID;
pub const JavaVM = [*c]const struct_JNIInvokeInterface;
pub const union_jvalue = extern union {
    z: jboolean,
    b: jbyte,
    c: jchar,
    s: jshort,
    i: jint,
    j: jlong,
    f: jfloat,
    d: jdouble,
    l: jobject,
};
pub const jvalue = union_jvalue;
pub const JNIInvalidRefType: c_int = 0;
pub const JNILocalRefType: c_int = 1;
pub const JNIGlobalRefType: c_int = 2;
pub const JNIWeakGlobalRefType: c_int = 3;
pub const enum_jobjectRefType = c_uint;
pub const jobjectRefType = enum_jobjectRefType;
pub const struct_JNINativeInterface = extern struct {
    reserved0: ?*anyopaque = null,
    reserved1: ?*anyopaque = null,
    reserved2: ?*anyopaque = null,
    reserved3: ?*anyopaque = null,
    GetVersion: ?*const fn ([*c]JNIEnv) callconv(.c) jint = null,
    DefineClass: ?*const fn ([*c]JNIEnv, [*c]const u8, jobject, [*c]const jbyte, jsize) callconv(.c) jclass = null,
    FindClass: ?*const fn ([*c]JNIEnv, [*c]const u8) callconv(.c) jclass = null,
    FromReflectedMethod: ?*const fn ([*c]JNIEnv, jobject) callconv(.c) jmethodID = null,
    FromReflectedField: ?*const fn ([*c]JNIEnv, jobject) callconv(.c) jfieldID = null,
    ToReflectedMethod: ?*const fn ([*c]JNIEnv, jclass, jmethodID, jboolean) callconv(.c) jobject = null,
    GetSuperclass: ?*const fn ([*c]JNIEnv, jclass) callconv(.c) jclass = null,
    IsAssignableFrom: ?*const fn ([*c]JNIEnv, jclass, jclass) callconv(.c) jboolean = null,
    ToReflectedField: ?*const fn ([*c]JNIEnv, jclass, jfieldID, jboolean) callconv(.c) jobject = null,
    Throw: ?*const fn ([*c]JNIEnv, jthrowable) callconv(.c) jint = null,
    ThrowNew: ?*const fn ([*c]JNIEnv, jclass, [*c]const u8) callconv(.c) jint = null,
    ExceptionOccurred: ?*const fn ([*c]JNIEnv) callconv(.c) jthrowable = null,
    ExceptionDescribe: ?*const fn ([*c]JNIEnv) callconv(.c) void = null,
    ExceptionClear: ?*const fn ([*c]JNIEnv) callconv(.c) void = null,
    FatalError: ?*const fn ([*c]JNIEnv, [*c]const u8) callconv(.c) void = null,
    PushLocalFrame: ?*const fn ([*c]JNIEnv, jint) callconv(.c) jint = null,
    PopLocalFrame: ?*const fn ([*c]JNIEnv, jobject) callconv(.c) jobject = null,
    NewGlobalRef: ?*const fn ([*c]JNIEnv, jobject) callconv(.c) jobject = null,
    DeleteGlobalRef: ?*const fn ([*c]JNIEnv, jobject) callconv(.c) void = null,
    DeleteLocalRef: ?*const fn ([*c]JNIEnv, jobject) callconv(.c) void = null,
    IsSameObject: ?*const fn ([*c]JNIEnv, jobject, jobject) callconv(.c) jboolean = null,
    NewLocalRef: ?*const fn ([*c]JNIEnv, jobject) callconv(.c) jobject = null,
    EnsureLocalCapacity: ?*const fn ([*c]JNIEnv, jint) callconv(.c) jint = null,
    AllocObject: ?*const fn ([*c]JNIEnv, jclass) callconv(.c) jobject = null,
    NewObject: ?*const fn ([*c]JNIEnv, jclass, jmethodID, ...) callconv(.c) jobject = null,
    NewObjectV: ?*const fn ([*c]JNIEnv, jclass, jmethodID, va_list) callconv(.c) jobject = null,
    NewObjectA: ?*const fn ([*c]JNIEnv, jclass, jmethodID, [*c]const jvalue) callconv(.c) jobject = null,
    GetObjectClass: ?*const fn ([*c]JNIEnv, jobject) callconv(.c) jclass = null,
    IsInstanceOf: ?*const fn ([*c]JNIEnv, jobject, jclass) callconv(.c) jboolean = null,
    GetMethodID: ?*const fn ([*c]JNIEnv, jclass, [*c]const u8, [*c]const u8) callconv(.c) jmethodID = null,
    CallObjectMethod: ?*const fn ([*c]JNIEnv, jobject, jmethodID, ...) callconv(.c) jobject = null,
    CallObjectMethodV: ?*const fn ([*c]JNIEnv, jobject, jmethodID, va_list) callconv(.c) jobject = null,
    CallObjectMethodA: ?*const fn ([*c]JNIEnv, jobject, jmethodID, [*c]const jvalue) callconv(.c) jobject = null,
    CallBooleanMethod: ?*const fn ([*c]JNIEnv, jobject, jmethodID, ...) callconv(.c) jboolean = null,
    CallBooleanMethodV: ?*const fn ([*c]JNIEnv, jobject, jmethodID, va_list) callconv(.c) jboolean = null,
    CallBooleanMethodA: ?*const fn ([*c]JNIEnv, jobject, jmethodID, [*c]const jvalue) callconv(.c) jboolean = null,
    CallByteMethod: ?*const fn ([*c]JNIEnv, jobject, jmethodID, ...) callconv(.c) jbyte = null,
    CallByteMethodV: ?*const fn ([*c]JNIEnv, jobject, jmethodID, va_list) callconv(.c) jbyte = null,
    CallByteMethodA: ?*const fn ([*c]JNIEnv, jobject, jmethodID, [*c]const jvalue) callconv(.c) jbyte = null,
    CallCharMethod: ?*const fn ([*c]JNIEnv, jobject, jmethodID, ...) callconv(.c) jchar = null,
    CallCharMethodV: ?*const fn ([*c]JNIEnv, jobject, jmethodID, va_list) callconv(.c) jchar = null,
    CallCharMethodA: ?*const fn ([*c]JNIEnv, jobject, jmethodID, [*c]const jvalue) callconv(.c) jchar = null,
    CallShortMethod: ?*const fn ([*c]JNIEnv, jobject, jmethodID, ...) callconv(.c) jshort = null,
    CallShortMethodV: ?*const fn ([*c]JNIEnv, jobject, jmethodID, va_list) callconv(.c) jshort = null,
    CallShortMethodA: ?*const fn ([*c]JNIEnv, jobject, jmethodID, [*c]const jvalue) callconv(.c) jshort = null,
    CallIntMethod: ?*const fn ([*c]JNIEnv, jobject, jmethodID, ...) callconv(.c) jint = null,
    CallIntMethodV: ?*const fn ([*c]JNIEnv, jobject, jmethodID, va_list) callconv(.c) jint = null,
    CallIntMethodA: ?*const fn ([*c]JNIEnv, jobject, jmethodID, [*c]const jvalue) callconv(.c) jint = null,
    CallLongMethod: ?*const fn ([*c]JNIEnv, jobject, jmethodID, ...) callconv(.c) jlong = null,
    CallLongMethodV: ?*const fn ([*c]JNIEnv, jobject, jmethodID, va_list) callconv(.c) jlong = null,
    CallLongMethodA: ?*const fn ([*c]JNIEnv, jobject, jmethodID, [*c]const jvalue) callconv(.c) jlong = null,
    CallFloatMethod: ?*const fn ([*c]JNIEnv, jobject, jmethodID, ...) callconv(.c) jfloat = null,
    CallFloatMethodV: ?*const fn ([*c]JNIEnv, jobject, jmethodID, va_list) callconv(.c) jfloat = null,
    CallFloatMethodA: ?*const fn ([*c]JNIEnv, jobject, jmethodID, [*c]const jvalue) callconv(.c) jfloat = null,
    CallDoubleMethod: ?*const fn ([*c]JNIEnv, jobject, jmethodID, ...) callconv(.c) jdouble = null,
    CallDoubleMethodV: ?*const fn ([*c]JNIEnv, jobject, jmethodID, va_list) callconv(.c) jdouble = null,
    CallDoubleMethodA: ?*const fn ([*c]JNIEnv, jobject, jmethodID, [*c]const jvalue) callconv(.c) jdouble = null,
    CallVoidMethod: ?*const fn ([*c]JNIEnv, jobject, jmethodID, ...) callconv(.c) void = null,
    CallVoidMethodV: ?*const fn ([*c]JNIEnv, jobject, jmethodID, va_list) callconv(.c) void = null,
    CallVoidMethodA: ?*const fn ([*c]JNIEnv, jobject, jmethodID, [*c]const jvalue) callconv(.c) void = null,
    CallNonvirtualObjectMethod: ?*const fn ([*c]JNIEnv, jobject, jclass, jmethodID, ...) callconv(.c) jobject = null,
    CallNonvirtualObjectMethodV: ?*const fn ([*c]JNIEnv, jobject, jclass, jmethodID, va_list) callconv(.c) jobject = null,
    CallNonvirtualObjectMethodA: ?*const fn ([*c]JNIEnv, jobject, jclass, jmethodID, [*c]const jvalue) callconv(.c) jobject = null,
    CallNonvirtualBooleanMethod: ?*const fn ([*c]JNIEnv, jobject, jclass, jmethodID, ...) callconv(.c) jboolean = null,
    CallNonvirtualBooleanMethodV: ?*const fn ([*c]JNIEnv, jobject, jclass, jmethodID, va_list) callconv(.c) jboolean = null,
    CallNonvirtualBooleanMethodA: ?*const fn ([*c]JNIEnv, jobject, jclass, jmethodID, [*c]const jvalue) callconv(.c) jboolean = null,
    CallNonvirtualByteMethod: ?*const fn ([*c]JNIEnv, jobject, jclass, jmethodID, ...) callconv(.c) jbyte = null,
    CallNonvirtualByteMethodV: ?*const fn ([*c]JNIEnv, jobject, jclass, jmethodID, va_list) callconv(.c) jbyte = null,
    CallNonvirtualByteMethodA: ?*const fn ([*c]JNIEnv, jobject, jclass, jmethodID, [*c]const jvalue) callconv(.c) jbyte = null,
    CallNonvirtualCharMethod: ?*const fn ([*c]JNIEnv, jobject, jclass, jmethodID, ...) callconv(.c) jchar = null,
    CallNonvirtualCharMethodV: ?*const fn ([*c]JNIEnv, jobject, jclass, jmethodID, va_list) callconv(.c) jchar = null,
    CallNonvirtualCharMethodA: ?*const fn ([*c]JNIEnv, jobject, jclass, jmethodID, [*c]const jvalue) callconv(.c) jchar = null,
    CallNonvirtualShortMethod: ?*const fn ([*c]JNIEnv, jobject, jclass, jmethodID, ...) callconv(.c) jshort = null,
    CallNonvirtualShortMethodV: ?*const fn ([*c]JNIEnv, jobject, jclass, jmethodID, va_list) callconv(.c) jshort = null,
    CallNonvirtualShortMethodA: ?*const fn ([*c]JNIEnv, jobject, jclass, jmethodID, [*c]const jvalue) callconv(.c) jshort = null,
    CallNonvirtualIntMethod: ?*const fn ([*c]JNIEnv, jobject, jclass, jmethodID, ...) callconv(.c) jint = null,
    CallNonvirtualIntMethodV: ?*const fn ([*c]JNIEnv, jobject, jclass, jmethodID, va_list) callconv(.c) jint = null,
    CallNonvirtualIntMethodA: ?*const fn ([*c]JNIEnv, jobject, jclass, jmethodID, [*c]const jvalue) callconv(.c) jint = null,
    CallNonvirtualLongMethod: ?*const fn ([*c]JNIEnv, jobject, jclass, jmethodID, ...) callconv(.c) jlong = null,
    CallNonvirtualLongMethodV: ?*const fn ([*c]JNIEnv, jobject, jclass, jmethodID, va_list) callconv(.c) jlong = null,
    CallNonvirtualLongMethodA: ?*const fn ([*c]JNIEnv, jobject, jclass, jmethodID, [*c]const jvalue) callconv(.c) jlong = null,
    CallNonvirtualFloatMethod: ?*const fn ([*c]JNIEnv, jobject, jclass, jmethodID, ...) callconv(.c) jfloat = null,
    CallNonvirtualFloatMethodV: ?*const fn ([*c]JNIEnv, jobject, jclass, jmethodID, va_list) callconv(.c) jfloat = null,
    CallNonvirtualFloatMethodA: ?*const fn ([*c]JNIEnv, jobject, jclass, jmethodID, [*c]const jvalue) callconv(.c) jfloat = null,
    CallNonvirtualDoubleMethod: ?*const fn ([*c]JNIEnv, jobject, jclass, jmethodID, ...) callconv(.c) jdouble = null,
    CallNonvirtualDoubleMethodV: ?*const fn ([*c]JNIEnv, jobject, jclass, jmethodID, va_list) callconv(.c) jdouble = null,
    CallNonvirtualDoubleMethodA: ?*const fn ([*c]JNIEnv, jobject, jclass, jmethodID, [*c]const jvalue) callconv(.c) jdouble = null,
    CallNonvirtualVoidMethod: ?*const fn ([*c]JNIEnv, jobject, jclass, jmethodID, ...) callconv(.c) void = null,
    CallNonvirtualVoidMethodV: ?*const fn ([*c]JNIEnv, jobject, jclass, jmethodID, va_list) callconv(.c) void = null,
    CallNonvirtualVoidMethodA: ?*const fn ([*c]JNIEnv, jobject, jclass, jmethodID, [*c]const jvalue) callconv(.c) void = null,
    GetFieldID: ?*const fn ([*c]JNIEnv, jclass, [*c]const u8, [*c]const u8) callconv(.c) jfieldID = null,
    GetObjectField: ?*const fn ([*c]JNIEnv, jobject, jfieldID) callconv(.c) jobject = null,
    GetBooleanField: ?*const fn ([*c]JNIEnv, jobject, jfieldID) callconv(.c) jboolean = null,
    GetByteField: ?*const fn ([*c]JNIEnv, jobject, jfieldID) callconv(.c) jbyte = null,
    GetCharField: ?*const fn ([*c]JNIEnv, jobject, jfieldID) callconv(.c) jchar = null,
    GetShortField: ?*const fn ([*c]JNIEnv, jobject, jfieldID) callconv(.c) jshort = null,
    GetIntField: ?*const fn ([*c]JNIEnv, jobject, jfieldID) callconv(.c) jint = null,
    GetLongField: ?*const fn ([*c]JNIEnv, jobject, jfieldID) callconv(.c) jlong = null,
    GetFloatField: ?*const fn ([*c]JNIEnv, jobject, jfieldID) callconv(.c) jfloat = null,
    GetDoubleField: ?*const fn ([*c]JNIEnv, jobject, jfieldID) callconv(.c) jdouble = null,
    SetObjectField: ?*const fn ([*c]JNIEnv, jobject, jfieldID, jobject) callconv(.c) void = null,
    SetBooleanField: ?*const fn ([*c]JNIEnv, jobject, jfieldID, jboolean) callconv(.c) void = null,
    SetByteField: ?*const fn ([*c]JNIEnv, jobject, jfieldID, jbyte) callconv(.c) void = null,
    SetCharField: ?*const fn ([*c]JNIEnv, jobject, jfieldID, jchar) callconv(.c) void = null,
    SetShortField: ?*const fn ([*c]JNIEnv, jobject, jfieldID, jshort) callconv(.c) void = null,
    SetIntField: ?*const fn ([*c]JNIEnv, jobject, jfieldID, jint) callconv(.c) void = null,
    SetLongField: ?*const fn ([*c]JNIEnv, jobject, jfieldID, jlong) callconv(.c) void = null,
    SetFloatField: ?*const fn ([*c]JNIEnv, jobject, jfieldID, jfloat) callconv(.c) void = null,
    SetDoubleField: ?*const fn ([*c]JNIEnv, jobject, jfieldID, jdouble) callconv(.c) void = null,
    GetStaticMethodID: ?*const fn ([*c]JNIEnv, jclass, [*c]const u8, [*c]const u8) callconv(.c) jmethodID = null,
    CallStaticObjectMethod: ?*const fn ([*c]JNIEnv, jclass, jmethodID, ...) callconv(.c) jobject = null,
    CallStaticObjectMethodV: ?*const fn ([*c]JNIEnv, jclass, jmethodID, va_list) callconv(.c) jobject = null,
    CallStaticObjectMethodA: ?*const fn ([*c]JNIEnv, jclass, jmethodID, [*c]const jvalue) callconv(.c) jobject = null,
    CallStaticBooleanMethod: ?*const fn ([*c]JNIEnv, jclass, jmethodID, ...) callconv(.c) jboolean = null,
    CallStaticBooleanMethodV: ?*const fn ([*c]JNIEnv, jclass, jmethodID, va_list) callconv(.c) jboolean = null,
    CallStaticBooleanMethodA: ?*const fn ([*c]JNIEnv, jclass, jmethodID, [*c]const jvalue) callconv(.c) jboolean = null,
    CallStaticByteMethod: ?*const fn ([*c]JNIEnv, jclass, jmethodID, ...) callconv(.c) jbyte = null,
    CallStaticByteMethodV: ?*const fn ([*c]JNIEnv, jclass, jmethodID, va_list) callconv(.c) jbyte = null,
    CallStaticByteMethodA: ?*const fn ([*c]JNIEnv, jclass, jmethodID, [*c]const jvalue) callconv(.c) jbyte = null,
    CallStaticCharMethod: ?*const fn ([*c]JNIEnv, jclass, jmethodID, ...) callconv(.c) jchar = null,
    CallStaticCharMethodV: ?*const fn ([*c]JNIEnv, jclass, jmethodID, va_list) callconv(.c) jchar = null,
    CallStaticCharMethodA: ?*const fn ([*c]JNIEnv, jclass, jmethodID, [*c]const jvalue) callconv(.c) jchar = null,
    CallStaticShortMethod: ?*const fn ([*c]JNIEnv, jclass, jmethodID, ...) callconv(.c) jshort = null,
    CallStaticShortMethodV: ?*const fn ([*c]JNIEnv, jclass, jmethodID, va_list) callconv(.c) jshort = null,
    CallStaticShortMethodA: ?*const fn ([*c]JNIEnv, jclass, jmethodID, [*c]const jvalue) callconv(.c) jshort = null,
    CallStaticIntMethod: ?*const fn ([*c]JNIEnv, jclass, jmethodID, ...) callconv(.c) jint = null,
    CallStaticIntMethodV: ?*const fn ([*c]JNIEnv, jclass, jmethodID, va_list) callconv(.c) jint = null,
    CallStaticIntMethodA: ?*const fn ([*c]JNIEnv, jclass, jmethodID, [*c]const jvalue) callconv(.c) jint = null,
    CallStaticLongMethod: ?*const fn ([*c]JNIEnv, jclass, jmethodID, ...) callconv(.c) jlong = null,
    CallStaticLongMethodV: ?*const fn ([*c]JNIEnv, jclass, jmethodID, va_list) callconv(.c) jlong = null,
    CallStaticLongMethodA: ?*const fn ([*c]JNIEnv, jclass, jmethodID, [*c]const jvalue) callconv(.c) jlong = null,
    CallStaticFloatMethod: ?*const fn ([*c]JNIEnv, jclass, jmethodID, ...) callconv(.c) jfloat = null,
    CallStaticFloatMethodV: ?*const fn ([*c]JNIEnv, jclass, jmethodID, va_list) callconv(.c) jfloat = null,
    CallStaticFloatMethodA: ?*const fn ([*c]JNIEnv, jclass, jmethodID, [*c]const jvalue) callconv(.c) jfloat = null,
    CallStaticDoubleMethod: ?*const fn ([*c]JNIEnv, jclass, jmethodID, ...) callconv(.c) jdouble = null,
    CallStaticDoubleMethodV: ?*const fn ([*c]JNIEnv, jclass, jmethodID, va_list) callconv(.c) jdouble = null,
    CallStaticDoubleMethodA: ?*const fn ([*c]JNIEnv, jclass, jmethodID, [*c]const jvalue) callconv(.c) jdouble = null,
    CallStaticVoidMethod: ?*const fn ([*c]JNIEnv, jclass, jmethodID, ...) callconv(.c) void = null,
    CallStaticVoidMethodV: ?*const fn ([*c]JNIEnv, jclass, jmethodID, va_list) callconv(.c) void = null,
    CallStaticVoidMethodA: ?*const fn ([*c]JNIEnv, jclass, jmethodID, [*c]const jvalue) callconv(.c) void = null,
    GetStaticFieldID: ?*const fn ([*c]JNIEnv, jclass, [*c]const u8, [*c]const u8) callconv(.c) jfieldID = null,
    GetStaticObjectField: ?*const fn ([*c]JNIEnv, jclass, jfieldID) callconv(.c) jobject = null,
    GetStaticBooleanField: ?*const fn ([*c]JNIEnv, jclass, jfieldID) callconv(.c) jboolean = null,
    GetStaticByteField: ?*const fn ([*c]JNIEnv, jclass, jfieldID) callconv(.c) jbyte = null,
    GetStaticCharField: ?*const fn ([*c]JNIEnv, jclass, jfieldID) callconv(.c) jchar = null,
    GetStaticShortField: ?*const fn ([*c]JNIEnv, jclass, jfieldID) callconv(.c) jshort = null,
    GetStaticIntField: ?*const fn ([*c]JNIEnv, jclass, jfieldID) callconv(.c) jint = null,
    GetStaticLongField: ?*const fn ([*c]JNIEnv, jclass, jfieldID) callconv(.c) jlong = null,
    GetStaticFloatField: ?*const fn ([*c]JNIEnv, jclass, jfieldID) callconv(.c) jfloat = null,
    GetStaticDoubleField: ?*const fn ([*c]JNIEnv, jclass, jfieldID) callconv(.c) jdouble = null,
    SetStaticObjectField: ?*const fn ([*c]JNIEnv, jclass, jfieldID, jobject) callconv(.c) void = null,
    SetStaticBooleanField: ?*const fn ([*c]JNIEnv, jclass, jfieldID, jboolean) callconv(.c) void = null,
    SetStaticByteField: ?*const fn ([*c]JNIEnv, jclass, jfieldID, jbyte) callconv(.c) void = null,
    SetStaticCharField: ?*const fn ([*c]JNIEnv, jclass, jfieldID, jchar) callconv(.c) void = null,
    SetStaticShortField: ?*const fn ([*c]JNIEnv, jclass, jfieldID, jshort) callconv(.c) void = null,
    SetStaticIntField: ?*const fn ([*c]JNIEnv, jclass, jfieldID, jint) callconv(.c) void = null,
    SetStaticLongField: ?*const fn ([*c]JNIEnv, jclass, jfieldID, jlong) callconv(.c) void = null,
    SetStaticFloatField: ?*const fn ([*c]JNIEnv, jclass, jfieldID, jfloat) callconv(.c) void = null,
    SetStaticDoubleField: ?*const fn ([*c]JNIEnv, jclass, jfieldID, jdouble) callconv(.c) void = null,
    NewString: ?*const fn ([*c]JNIEnv, [*c]const jchar, jsize) callconv(.c) jstring = null,
    GetStringLength: ?*const fn ([*c]JNIEnv, jstring) callconv(.c) jsize = null,
    GetStringChars: ?*const fn ([*c]JNIEnv, jstring, [*c]jboolean) callconv(.c) [*c]const jchar = null,
    ReleaseStringChars: ?*const fn ([*c]JNIEnv, jstring, [*c]const jchar) callconv(.c) void = null,
    NewStringUTF: ?*const fn ([*c]JNIEnv, [*c]const u8) callconv(.c) jstring = null,
    GetStringUTFLength: ?*const fn ([*c]JNIEnv, jstring) callconv(.c) jsize = null,
    GetStringUTFChars: ?*const fn ([*c]JNIEnv, jstring, [*c]jboolean) callconv(.c) [*c]const u8 = null,
    ReleaseStringUTFChars: ?*const fn ([*c]JNIEnv, jstring, [*c]const u8) callconv(.c) void = null,
    GetArrayLength: ?*const fn ([*c]JNIEnv, jarray) callconv(.c) jsize = null,
    NewObjectArray: ?*const fn ([*c]JNIEnv, jsize, jclass, jobject) callconv(.c) jobjectArray = null,
    GetObjectArrayElement: ?*const fn ([*c]JNIEnv, jobjectArray, jsize) callconv(.c) jobject = null,
    SetObjectArrayElement: ?*const fn ([*c]JNIEnv, jobjectArray, jsize, jobject) callconv(.c) void = null,
    NewBooleanArray: ?*const fn ([*c]JNIEnv, jsize) callconv(.c) jbooleanArray = null,
    NewByteArray: ?*const fn ([*c]JNIEnv, jsize) callconv(.c) jbyteArray = null,
    NewCharArray: ?*const fn ([*c]JNIEnv, jsize) callconv(.c) jcharArray = null,
    NewShortArray: ?*const fn ([*c]JNIEnv, jsize) callconv(.c) jshortArray = null,
    NewIntArray: ?*const fn ([*c]JNIEnv, jsize) callconv(.c) jintArray = null,
    NewLongArray: ?*const fn ([*c]JNIEnv, jsize) callconv(.c) jlongArray = null,
    NewFloatArray: ?*const fn ([*c]JNIEnv, jsize) callconv(.c) jfloatArray = null,
    NewDoubleArray: ?*const fn ([*c]JNIEnv, jsize) callconv(.c) jdoubleArray = null,
    GetBooleanArrayElements: ?*const fn ([*c]JNIEnv, jbooleanArray, [*c]jboolean) callconv(.c) [*c]jboolean = null,
    GetByteArrayElements: ?*const fn ([*c]JNIEnv, jbyteArray, [*c]jboolean) callconv(.c) [*c]jbyte = null,
    GetCharArrayElements: ?*const fn ([*c]JNIEnv, jcharArray, [*c]jboolean) callconv(.c) [*c]jchar = null,
    GetShortArrayElements: ?*const fn ([*c]JNIEnv, jshortArray, [*c]jboolean) callconv(.c) [*c]jshort = null,
    GetIntArrayElements: ?*const fn ([*c]JNIEnv, jintArray, [*c]jboolean) callconv(.c) [*c]jint = null,
    GetLongArrayElements: ?*const fn ([*c]JNIEnv, jlongArray, [*c]jboolean) callconv(.c) [*c]jlong = null,
    GetFloatArrayElements: ?*const fn ([*c]JNIEnv, jfloatArray, [*c]jboolean) callconv(.c) [*c]jfloat = null,
    GetDoubleArrayElements: ?*const fn ([*c]JNIEnv, jdoubleArray, [*c]jboolean) callconv(.c) [*c]jdouble = null,
    ReleaseBooleanArrayElements: ?*const fn ([*c]JNIEnv, jbooleanArray, [*c]jboolean, jint) callconv(.c) void = null,
    ReleaseByteArrayElements: ?*const fn ([*c]JNIEnv, jbyteArray, [*c]jbyte, jint) callconv(.c) void = null,
    ReleaseCharArrayElements: ?*const fn ([*c]JNIEnv, jcharArray, [*c]jchar, jint) callconv(.c) void = null,
    ReleaseShortArrayElements: ?*const fn ([*c]JNIEnv, jshortArray, [*c]jshort, jint) callconv(.c) void = null,
    ReleaseIntArrayElements: ?*const fn ([*c]JNIEnv, jintArray, [*c]jint, jint) callconv(.c) void = null,
    ReleaseLongArrayElements: ?*const fn ([*c]JNIEnv, jlongArray, [*c]jlong, jint) callconv(.c) void = null,
    ReleaseFloatArrayElements: ?*const fn ([*c]JNIEnv, jfloatArray, [*c]jfloat, jint) callconv(.c) void = null,
    ReleaseDoubleArrayElements: ?*const fn ([*c]JNIEnv, jdoubleArray, [*c]jdouble, jint) callconv(.c) void = null,
    GetBooleanArrayRegion: ?*const fn ([*c]JNIEnv, jbooleanArray, jsize, jsize, [*c]jboolean) callconv(.c) void = null,
    GetByteArrayRegion: ?*const fn ([*c]JNIEnv, jbyteArray, jsize, jsize, [*c]jbyte) callconv(.c) void = null,
    GetCharArrayRegion: ?*const fn ([*c]JNIEnv, jcharArray, jsize, jsize, [*c]jchar) callconv(.c) void = null,
    GetShortArrayRegion: ?*const fn ([*c]JNIEnv, jshortArray, jsize, jsize, [*c]jshort) callconv(.c) void = null,
    GetIntArrayRegion: ?*const fn ([*c]JNIEnv, jintArray, jsize, jsize, [*c]jint) callconv(.c) void = null,
    GetLongArrayRegion: ?*const fn ([*c]JNIEnv, jlongArray, jsize, jsize, [*c]jlong) callconv(.c) void = null,
    GetFloatArrayRegion: ?*const fn ([*c]JNIEnv, jfloatArray, jsize, jsize, [*c]jfloat) callconv(.c) void = null,
    GetDoubleArrayRegion: ?*const fn ([*c]JNIEnv, jdoubleArray, jsize, jsize, [*c]jdouble) callconv(.c) void = null,
    SetBooleanArrayRegion: ?*const fn ([*c]JNIEnv, jbooleanArray, jsize, jsize, [*c]const jboolean) callconv(.c) void = null,
    SetByteArrayRegion: ?*const fn ([*c]JNIEnv, jbyteArray, jsize, jsize, [*c]const jbyte) callconv(.c) void = null,
    SetCharArrayRegion: ?*const fn ([*c]JNIEnv, jcharArray, jsize, jsize, [*c]const jchar) callconv(.c) void = null,
    SetShortArrayRegion: ?*const fn ([*c]JNIEnv, jshortArray, jsize, jsize, [*c]const jshort) callconv(.c) void = null,
    SetIntArrayRegion: ?*const fn ([*c]JNIEnv, jintArray, jsize, jsize, [*c]const jint) callconv(.c) void = null,
    SetLongArrayRegion: ?*const fn ([*c]JNIEnv, jlongArray, jsize, jsize, [*c]const jlong) callconv(.c) void = null,
    SetFloatArrayRegion: ?*const fn ([*c]JNIEnv, jfloatArray, jsize, jsize, [*c]const jfloat) callconv(.c) void = null,
    SetDoubleArrayRegion: ?*const fn ([*c]JNIEnv, jdoubleArray, jsize, jsize, [*c]const jdouble) callconv(.c) void = null,
    RegisterNatives: ?*const fn ([*c]JNIEnv, jclass, [*c]const JNINativeMethod, jint) callconv(.c) jint = null,
    UnregisterNatives: ?*const fn ([*c]JNIEnv, jclass) callconv(.c) jint = null,
    MonitorEnter: ?*const fn ([*c]JNIEnv, jobject) callconv(.c) jint = null,
    MonitorExit: ?*const fn ([*c]JNIEnv, jobject) callconv(.c) jint = null,
    GetJavaVM: ?*const fn ([*c]JNIEnv, [*c][*c]JavaVM) callconv(.c) jint = null,
    GetStringRegion: ?*const fn ([*c]JNIEnv, jstring, jsize, jsize, [*c]jchar) callconv(.c) void = null,
    GetStringUTFRegion: ?*const fn ([*c]JNIEnv, jstring, jsize, jsize, [*c]u8) callconv(.c) void = null,
    GetPrimitiveArrayCritical: ?*const fn ([*c]JNIEnv, jarray, [*c]jboolean) callconv(.c) ?*anyopaque = null,
    ReleasePrimitiveArrayCritical: ?*const fn ([*c]JNIEnv, jarray, ?*anyopaque, jint) callconv(.c) void = null,
    GetStringCritical: ?*const fn ([*c]JNIEnv, jstring, [*c]jboolean) callconv(.c) [*c]const jchar = null,
    ReleaseStringCritical: ?*const fn ([*c]JNIEnv, jstring, [*c]const jchar) callconv(.c) void = null,
    NewWeakGlobalRef: ?*const fn ([*c]JNIEnv, jobject) callconv(.c) jweak = null,
    DeleteWeakGlobalRef: ?*const fn ([*c]JNIEnv, jweak) callconv(.c) void = null,
    ExceptionCheck: ?*const fn ([*c]JNIEnv) callconv(.c) jboolean = null,
    NewDirectByteBuffer: ?*const fn ([*c]JNIEnv, ?*anyopaque, jlong) callconv(.c) jobject = null,
    GetDirectBufferAddress: ?*const fn ([*c]JNIEnv, jobject) callconv(.c) ?*anyopaque = null,
    GetDirectBufferCapacity: ?*const fn ([*c]JNIEnv, jobject) callconv(.c) jlong = null,
    GetObjectRefType: ?*const fn ([*c]JNIEnv, jobject) callconv(.c) jobjectRefType = null,
};
pub const JNIEnv = [*c]const struct_JNINativeInterface;
pub const struct_JNIInvokeInterface = extern struct {
    reserved0: ?*anyopaque = null,
    reserved1: ?*anyopaque = null,
    reserved2: ?*anyopaque = null,
    DestroyJavaVM: ?*const fn ([*c]JavaVM) callconv(.c) jint = null,
    AttachCurrentThread: ?*const fn ([*c]JavaVM, [*c][*c]JNIEnv, ?*anyopaque) callconv(.c) jint = null,
    DetachCurrentThread: ?*const fn ([*c]JavaVM) callconv(.c) jint = null,
    GetEnv: ?*const fn ([*c]JavaVM, [*c]?*anyopaque, jint) callconv(.c) jint = null,
    AttachCurrentThreadAsDaemon: ?*const fn ([*c]JavaVM, [*c][*c]JNIEnv, ?*anyopaque) callconv(.c) jint = null,
};
pub const JNINativeMethod = extern struct {
    name: [*c]const u8 = null,
    signature: [*c]const u8 = null,
    fnPtr: ?*anyopaque = null,
};
pub const struct__JNIEnv = extern struct {
    functions: [*c]const struct_JNINativeInterface = null,
};
pub const struct__JavaVM = extern struct {
    functions: [*c]const struct_JNIInvokeInterface = null,
};
pub const C_JNIEnv = [*c]const struct_JNINativeInterface;
pub const struct_JavaVMAttachArgs = extern struct {
    version: jint = 0,
    name: [*c]const u8 = null,
    group: jobject = null,
};
pub const JavaVMAttachArgs = struct_JavaVMAttachArgs;
pub const struct_JavaVMOption = extern struct {
    optionString: [*c]const u8 = null,
    extraInfo: ?*anyopaque = null,
};
pub const JavaVMOption = struct_JavaVMOption;
pub const struct_JavaVMInitArgs = extern struct {
    version: jint = 0,
    nOptions: jint = 0,
    options: [*c]JavaVMOption = null,
    ignoreUnrecognized: jboolean = 0,
};
pub const JavaVMInitArgs = struct_JavaVMInitArgs;
pub extern fn JNI_GetDefaultJavaVMInitArgs(?*anyopaque) jint;
pub extern fn JNI_CreateJavaVM([*c][*c]JavaVM, [*c][*c]JNIEnv, ?*anyopaque) jint;
pub extern fn JNI_GetCreatedJavaVMs([*c][*c]JavaVM, jsize, [*c]jsize) jint;
pub extern fn JNI_OnLoad(vm: [*c]JavaVM, reserved: ?*anyopaque) jint;
pub extern fn JNI_OnUnload(vm: [*c]JavaVM, reserved: ?*anyopaque) void;
pub const struct_AAssetManager = opaque {
    pub const AAssetManager_openDir = __root.AAssetManager_openDir;
    pub const AAssetManager_open = __root.AAssetManager_open;
    pub const openDir = __root.AAssetManager_openDir;
    pub const open = __root.AAssetManager_open;
};
pub const AAssetManager = struct_AAssetManager;
pub const struct_AAssetDir = opaque {
    pub const AAssetDir_getNextFileName = __root.AAssetDir_getNextFileName;
    pub const AAssetDir_rewind = __root.AAssetDir_rewind;
    pub const AAssetDir_close = __root.AAssetDir_close;
    pub const getNextFileName = __root.AAssetDir_getNextFileName;
    pub const rewind = __root.AAssetDir_rewind;
    pub const close = __root.AAssetDir_close;
};
pub const AAssetDir = struct_AAssetDir;
pub const struct_AAsset = opaque {
    pub const AAsset_read = __root.AAsset_read;
    pub const AAsset_seek = __root.AAsset_seek;
    pub const AAsset_seek64 = __root.AAsset_seek64;
    pub const AAsset_close = __root.AAsset_close;
    pub const AAsset_getBuffer = __root.AAsset_getBuffer;
    pub const AAsset_getLength = __root.AAsset_getLength;
    pub const AAsset_getLength64 = __root.AAsset_getLength64;
    pub const AAsset_getRemainingLength = __root.AAsset_getRemainingLength;
    pub const AAsset_getRemainingLength64 = __root.AAsset_getRemainingLength64;
    pub const AAsset_openFileDescriptor = __root.AAsset_openFileDescriptor;
    pub const AAsset_openFileDescriptor64 = __root.AAsset_openFileDescriptor64;
    pub const AAsset_isAllocated = __root.AAsset_isAllocated;
    pub const read = __root.AAsset_read;
    pub const seek = __root.AAsset_seek;
    pub const seek64 = __root.AAsset_seek64;
    pub const close = __root.AAsset_close;
    pub const getBuffer = __root.AAsset_getBuffer;
    pub const getLength = __root.AAsset_getLength;
    pub const getLength64 = __root.AAsset_getLength64;
    pub const getRemainingLength = __root.AAsset_getRemainingLength;
    pub const getRemainingLength64 = __root.AAsset_getRemainingLength64;
    pub const openFileDescriptor = __root.AAsset_openFileDescriptor;
    pub const openFileDescriptor64 = __root.AAsset_openFileDescriptor64;
    pub const isAllocated = __root.AAsset_isAllocated;
};
pub const AAsset = struct_AAsset;
pub const AASSET_MODE_UNKNOWN: c_int = 0;
pub const AASSET_MODE_RANDOM: c_int = 1;
pub const AASSET_MODE_STREAMING: c_int = 2;
pub const AASSET_MODE_BUFFER: c_int = 3;
const enum_unnamed_2 = c_uint;
pub extern fn AAssetManager_openDir(mgr: ?*AAssetManager, dirName: [*c]const u8) ?*AAssetDir;
pub extern fn AAssetManager_open(mgr: ?*AAssetManager, filename: [*c]const u8, mode: c_int) ?*AAsset;
pub extern fn AAssetDir_getNextFileName(assetDir: ?*AAssetDir) [*c]const u8;
pub extern fn AAssetDir_rewind(assetDir: ?*AAssetDir) void;
pub extern fn AAssetDir_close(assetDir: ?*AAssetDir) void;
pub extern fn AAsset_read(asset: ?*AAsset, buf: ?*anyopaque, count: usize) c_int;
pub extern fn AAsset_seek(asset: ?*AAsset, offset: off_t, whence: c_int) off_t;
pub extern fn AAsset_seek64(asset: ?*AAsset, offset: off64_t, whence: c_int) off64_t;
pub extern fn AAsset_close(asset: ?*AAsset) void;
pub extern fn AAsset_getBuffer(asset: ?*AAsset) ?*const anyopaque;
pub extern fn AAsset_getLength(asset: ?*AAsset) off_t;
pub extern fn AAsset_getLength64(asset: ?*AAsset) off64_t;
pub extern fn AAsset_getRemainingLength(asset: ?*AAsset) off_t;
pub extern fn AAsset_getRemainingLength64(asset: ?*AAsset) off64_t;
pub extern fn AAsset_openFileDescriptor(asset: ?*AAsset, outStart: [*c]off_t, outLength: [*c]off_t) c_int;
pub extern fn AAsset_openFileDescriptor64(asset: ?*AAsset, outStart: [*c]off64_t, outLength: [*c]off64_t) c_int;
pub extern fn AAsset_isAllocated(asset: ?*AAsset) c_int;
pub const AKEYCODE_UNKNOWN: c_int = 0;
pub const AKEYCODE_SOFT_LEFT: c_int = 1;
pub const AKEYCODE_SOFT_RIGHT: c_int = 2;
pub const AKEYCODE_HOME: c_int = 3;
pub const AKEYCODE_BACK: c_int = 4;
pub const AKEYCODE_CALL: c_int = 5;
pub const AKEYCODE_ENDCALL: c_int = 6;
pub const AKEYCODE_0: c_int = 7;
pub const AKEYCODE_1: c_int = 8;
pub const AKEYCODE_2: c_int = 9;
pub const AKEYCODE_3: c_int = 10;
pub const AKEYCODE_4: c_int = 11;
pub const AKEYCODE_5: c_int = 12;
pub const AKEYCODE_6: c_int = 13;
pub const AKEYCODE_7: c_int = 14;
pub const AKEYCODE_8: c_int = 15;
pub const AKEYCODE_9: c_int = 16;
pub const AKEYCODE_STAR: c_int = 17;
pub const AKEYCODE_POUND: c_int = 18;
pub const AKEYCODE_DPAD_UP: c_int = 19;
pub const AKEYCODE_DPAD_DOWN: c_int = 20;
pub const AKEYCODE_DPAD_LEFT: c_int = 21;
pub const AKEYCODE_DPAD_RIGHT: c_int = 22;
pub const AKEYCODE_DPAD_CENTER: c_int = 23;
pub const AKEYCODE_VOLUME_UP: c_int = 24;
pub const AKEYCODE_VOLUME_DOWN: c_int = 25;
pub const AKEYCODE_POWER: c_int = 26;
pub const AKEYCODE_CAMERA: c_int = 27;
pub const AKEYCODE_CLEAR: c_int = 28;
pub const AKEYCODE_A: c_int = 29;
pub const AKEYCODE_B: c_int = 30;
pub const AKEYCODE_C: c_int = 31;
pub const AKEYCODE_D: c_int = 32;
pub const AKEYCODE_E: c_int = 33;
pub const AKEYCODE_F: c_int = 34;
pub const AKEYCODE_G: c_int = 35;
pub const AKEYCODE_H: c_int = 36;
pub const AKEYCODE_I: c_int = 37;
pub const AKEYCODE_J: c_int = 38;
pub const AKEYCODE_K: c_int = 39;
pub const AKEYCODE_L: c_int = 40;
pub const AKEYCODE_M: c_int = 41;
pub const AKEYCODE_N: c_int = 42;
pub const AKEYCODE_O: c_int = 43;
pub const AKEYCODE_P: c_int = 44;
pub const AKEYCODE_Q: c_int = 45;
pub const AKEYCODE_R: c_int = 46;
pub const AKEYCODE_S: c_int = 47;
pub const AKEYCODE_T: c_int = 48;
pub const AKEYCODE_U: c_int = 49;
pub const AKEYCODE_V: c_int = 50;
pub const AKEYCODE_W: c_int = 51;
pub const AKEYCODE_X: c_int = 52;
pub const AKEYCODE_Y: c_int = 53;
pub const AKEYCODE_Z: c_int = 54;
pub const AKEYCODE_COMMA: c_int = 55;
pub const AKEYCODE_PERIOD: c_int = 56;
pub const AKEYCODE_ALT_LEFT: c_int = 57;
pub const AKEYCODE_ALT_RIGHT: c_int = 58;
pub const AKEYCODE_SHIFT_LEFT: c_int = 59;
pub const AKEYCODE_SHIFT_RIGHT: c_int = 60;
pub const AKEYCODE_TAB: c_int = 61;
pub const AKEYCODE_SPACE: c_int = 62;
pub const AKEYCODE_SYM: c_int = 63;
pub const AKEYCODE_EXPLORER: c_int = 64;
pub const AKEYCODE_ENVELOPE: c_int = 65;
pub const AKEYCODE_ENTER: c_int = 66;
pub const AKEYCODE_DEL: c_int = 67;
pub const AKEYCODE_GRAVE: c_int = 68;
pub const AKEYCODE_MINUS: c_int = 69;
pub const AKEYCODE_EQUALS: c_int = 70;
pub const AKEYCODE_LEFT_BRACKET: c_int = 71;
pub const AKEYCODE_RIGHT_BRACKET: c_int = 72;
pub const AKEYCODE_BACKSLASH: c_int = 73;
pub const AKEYCODE_SEMICOLON: c_int = 74;
pub const AKEYCODE_APOSTROPHE: c_int = 75;
pub const AKEYCODE_SLASH: c_int = 76;
pub const AKEYCODE_AT: c_int = 77;
pub const AKEYCODE_NUM: c_int = 78;
pub const AKEYCODE_HEADSETHOOK: c_int = 79;
pub const AKEYCODE_FOCUS: c_int = 80;
pub const AKEYCODE_PLUS: c_int = 81;
pub const AKEYCODE_MENU: c_int = 82;
pub const AKEYCODE_NOTIFICATION: c_int = 83;
pub const AKEYCODE_SEARCH: c_int = 84;
pub const AKEYCODE_MEDIA_PLAY_PAUSE: c_int = 85;
pub const AKEYCODE_MEDIA_STOP: c_int = 86;
pub const AKEYCODE_MEDIA_NEXT: c_int = 87;
pub const AKEYCODE_MEDIA_PREVIOUS: c_int = 88;
pub const AKEYCODE_MEDIA_REWIND: c_int = 89;
pub const AKEYCODE_MEDIA_FAST_FORWARD: c_int = 90;
pub const AKEYCODE_MUTE: c_int = 91;
pub const AKEYCODE_PAGE_UP: c_int = 92;
pub const AKEYCODE_PAGE_DOWN: c_int = 93;
pub const AKEYCODE_PICTSYMBOLS: c_int = 94;
pub const AKEYCODE_SWITCH_CHARSET: c_int = 95;
pub const AKEYCODE_BUTTON_A: c_int = 96;
pub const AKEYCODE_BUTTON_B: c_int = 97;
pub const AKEYCODE_BUTTON_C: c_int = 98;
pub const AKEYCODE_BUTTON_X: c_int = 99;
pub const AKEYCODE_BUTTON_Y: c_int = 100;
pub const AKEYCODE_BUTTON_Z: c_int = 101;
pub const AKEYCODE_BUTTON_L1: c_int = 102;
pub const AKEYCODE_BUTTON_R1: c_int = 103;
pub const AKEYCODE_BUTTON_L2: c_int = 104;
pub const AKEYCODE_BUTTON_R2: c_int = 105;
pub const AKEYCODE_BUTTON_THUMBL: c_int = 106;
pub const AKEYCODE_BUTTON_THUMBR: c_int = 107;
pub const AKEYCODE_BUTTON_START: c_int = 108;
pub const AKEYCODE_BUTTON_SELECT: c_int = 109;
pub const AKEYCODE_BUTTON_MODE: c_int = 110;
pub const AKEYCODE_ESCAPE: c_int = 111;
pub const AKEYCODE_FORWARD_DEL: c_int = 112;
pub const AKEYCODE_CTRL_LEFT: c_int = 113;
pub const AKEYCODE_CTRL_RIGHT: c_int = 114;
pub const AKEYCODE_CAPS_LOCK: c_int = 115;
pub const AKEYCODE_SCROLL_LOCK: c_int = 116;
pub const AKEYCODE_META_LEFT: c_int = 117;
pub const AKEYCODE_META_RIGHT: c_int = 118;
pub const AKEYCODE_FUNCTION: c_int = 119;
pub const AKEYCODE_SYSRQ: c_int = 120;
pub const AKEYCODE_BREAK: c_int = 121;
pub const AKEYCODE_MOVE_HOME: c_int = 122;
pub const AKEYCODE_MOVE_END: c_int = 123;
pub const AKEYCODE_INSERT: c_int = 124;
pub const AKEYCODE_FORWARD: c_int = 125;
pub const AKEYCODE_MEDIA_PLAY: c_int = 126;
pub const AKEYCODE_MEDIA_PAUSE: c_int = 127;
pub const AKEYCODE_MEDIA_CLOSE: c_int = 128;
pub const AKEYCODE_MEDIA_EJECT: c_int = 129;
pub const AKEYCODE_MEDIA_RECORD: c_int = 130;
pub const AKEYCODE_F1: c_int = 131;
pub const AKEYCODE_F2: c_int = 132;
pub const AKEYCODE_F3: c_int = 133;
pub const AKEYCODE_F4: c_int = 134;
pub const AKEYCODE_F5: c_int = 135;
pub const AKEYCODE_F6: c_int = 136;
pub const AKEYCODE_F7: c_int = 137;
pub const AKEYCODE_F8: c_int = 138;
pub const AKEYCODE_F9: c_int = 139;
pub const AKEYCODE_F10: c_int = 140;
pub const AKEYCODE_F11: c_int = 141;
pub const AKEYCODE_F12: c_int = 142;
pub const AKEYCODE_NUM_LOCK: c_int = 143;
pub const AKEYCODE_NUMPAD_0: c_int = 144;
pub const AKEYCODE_NUMPAD_1: c_int = 145;
pub const AKEYCODE_NUMPAD_2: c_int = 146;
pub const AKEYCODE_NUMPAD_3: c_int = 147;
pub const AKEYCODE_NUMPAD_4: c_int = 148;
pub const AKEYCODE_NUMPAD_5: c_int = 149;
pub const AKEYCODE_NUMPAD_6: c_int = 150;
pub const AKEYCODE_NUMPAD_7: c_int = 151;
pub const AKEYCODE_NUMPAD_8: c_int = 152;
pub const AKEYCODE_NUMPAD_9: c_int = 153;
pub const AKEYCODE_NUMPAD_DIVIDE: c_int = 154;
pub const AKEYCODE_NUMPAD_MULTIPLY: c_int = 155;
pub const AKEYCODE_NUMPAD_SUBTRACT: c_int = 156;
pub const AKEYCODE_NUMPAD_ADD: c_int = 157;
pub const AKEYCODE_NUMPAD_DOT: c_int = 158;
pub const AKEYCODE_NUMPAD_COMMA: c_int = 159;
pub const AKEYCODE_NUMPAD_ENTER: c_int = 160;
pub const AKEYCODE_NUMPAD_EQUALS: c_int = 161;
pub const AKEYCODE_NUMPAD_LEFT_PAREN: c_int = 162;
pub const AKEYCODE_NUMPAD_RIGHT_PAREN: c_int = 163;
pub const AKEYCODE_VOLUME_MUTE: c_int = 164;
pub const AKEYCODE_INFO: c_int = 165;
pub const AKEYCODE_CHANNEL_UP: c_int = 166;
pub const AKEYCODE_CHANNEL_DOWN: c_int = 167;
pub const AKEYCODE_ZOOM_IN: c_int = 168;
pub const AKEYCODE_ZOOM_OUT: c_int = 169;
pub const AKEYCODE_TV: c_int = 170;
pub const AKEYCODE_WINDOW: c_int = 171;
pub const AKEYCODE_GUIDE: c_int = 172;
pub const AKEYCODE_DVR: c_int = 173;
pub const AKEYCODE_BOOKMARK: c_int = 174;
pub const AKEYCODE_CAPTIONS: c_int = 175;
pub const AKEYCODE_SETTINGS: c_int = 176;
pub const AKEYCODE_TV_POWER: c_int = 177;
pub const AKEYCODE_TV_INPUT: c_int = 178;
pub const AKEYCODE_STB_POWER: c_int = 179;
pub const AKEYCODE_STB_INPUT: c_int = 180;
pub const AKEYCODE_AVR_POWER: c_int = 181;
pub const AKEYCODE_AVR_INPUT: c_int = 182;
pub const AKEYCODE_PROG_RED: c_int = 183;
pub const AKEYCODE_PROG_GREEN: c_int = 184;
pub const AKEYCODE_PROG_YELLOW: c_int = 185;
pub const AKEYCODE_PROG_BLUE: c_int = 186;
pub const AKEYCODE_APP_SWITCH: c_int = 187;
pub const AKEYCODE_BUTTON_1: c_int = 188;
pub const AKEYCODE_BUTTON_2: c_int = 189;
pub const AKEYCODE_BUTTON_3: c_int = 190;
pub const AKEYCODE_BUTTON_4: c_int = 191;
pub const AKEYCODE_BUTTON_5: c_int = 192;
pub const AKEYCODE_BUTTON_6: c_int = 193;
pub const AKEYCODE_BUTTON_7: c_int = 194;
pub const AKEYCODE_BUTTON_8: c_int = 195;
pub const AKEYCODE_BUTTON_9: c_int = 196;
pub const AKEYCODE_BUTTON_10: c_int = 197;
pub const AKEYCODE_BUTTON_11: c_int = 198;
pub const AKEYCODE_BUTTON_12: c_int = 199;
pub const AKEYCODE_BUTTON_13: c_int = 200;
pub const AKEYCODE_BUTTON_14: c_int = 201;
pub const AKEYCODE_BUTTON_15: c_int = 202;
pub const AKEYCODE_BUTTON_16: c_int = 203;
pub const AKEYCODE_LANGUAGE_SWITCH: c_int = 204;
pub const AKEYCODE_MANNER_MODE: c_int = 205;
pub const AKEYCODE_3D_MODE: c_int = 206;
pub const AKEYCODE_CONTACTS: c_int = 207;
pub const AKEYCODE_CALENDAR: c_int = 208;
pub const AKEYCODE_MUSIC: c_int = 209;
pub const AKEYCODE_CALCULATOR: c_int = 210;
pub const AKEYCODE_ZENKAKU_HANKAKU: c_int = 211;
pub const AKEYCODE_EISU: c_int = 212;
pub const AKEYCODE_MUHENKAN: c_int = 213;
pub const AKEYCODE_HENKAN: c_int = 214;
pub const AKEYCODE_KATAKANA_HIRAGANA: c_int = 215;
pub const AKEYCODE_YEN: c_int = 216;
pub const AKEYCODE_RO: c_int = 217;
pub const AKEYCODE_KANA: c_int = 218;
pub const AKEYCODE_ASSIST: c_int = 219;
pub const AKEYCODE_BRIGHTNESS_DOWN: c_int = 220;
pub const AKEYCODE_BRIGHTNESS_UP: c_int = 221;
pub const AKEYCODE_MEDIA_AUDIO_TRACK: c_int = 222;
pub const AKEYCODE_SLEEP: c_int = 223;
pub const AKEYCODE_WAKEUP: c_int = 224;
pub const AKEYCODE_PAIRING: c_int = 225;
pub const AKEYCODE_MEDIA_TOP_MENU: c_int = 226;
pub const AKEYCODE_11: c_int = 227;
pub const AKEYCODE_12: c_int = 228;
pub const AKEYCODE_LAST_CHANNEL: c_int = 229;
pub const AKEYCODE_TV_DATA_SERVICE: c_int = 230;
pub const AKEYCODE_VOICE_ASSIST: c_int = 231;
pub const AKEYCODE_TV_RADIO_SERVICE: c_int = 232;
pub const AKEYCODE_TV_TELETEXT: c_int = 233;
pub const AKEYCODE_TV_NUMBER_ENTRY: c_int = 234;
pub const AKEYCODE_TV_TERRESTRIAL_ANALOG: c_int = 235;
pub const AKEYCODE_TV_TERRESTRIAL_DIGITAL: c_int = 236;
pub const AKEYCODE_TV_SATELLITE: c_int = 237;
pub const AKEYCODE_TV_SATELLITE_BS: c_int = 238;
pub const AKEYCODE_TV_SATELLITE_CS: c_int = 239;
pub const AKEYCODE_TV_SATELLITE_SERVICE: c_int = 240;
pub const AKEYCODE_TV_NETWORK: c_int = 241;
pub const AKEYCODE_TV_ANTENNA_CABLE: c_int = 242;
pub const AKEYCODE_TV_INPUT_HDMI_1: c_int = 243;
pub const AKEYCODE_TV_INPUT_HDMI_2: c_int = 244;
pub const AKEYCODE_TV_INPUT_HDMI_3: c_int = 245;
pub const AKEYCODE_TV_INPUT_HDMI_4: c_int = 246;
pub const AKEYCODE_TV_INPUT_COMPOSITE_1: c_int = 247;
pub const AKEYCODE_TV_INPUT_COMPOSITE_2: c_int = 248;
pub const AKEYCODE_TV_INPUT_COMPONENT_1: c_int = 249;
pub const AKEYCODE_TV_INPUT_COMPONENT_2: c_int = 250;
pub const AKEYCODE_TV_INPUT_VGA_1: c_int = 251;
pub const AKEYCODE_TV_AUDIO_DESCRIPTION: c_int = 252;
pub const AKEYCODE_TV_AUDIO_DESCRIPTION_MIX_UP: c_int = 253;
pub const AKEYCODE_TV_AUDIO_DESCRIPTION_MIX_DOWN: c_int = 254;
pub const AKEYCODE_TV_ZOOM_MODE: c_int = 255;
pub const AKEYCODE_TV_CONTENTS_MENU: c_int = 256;
pub const AKEYCODE_TV_MEDIA_CONTEXT_MENU: c_int = 257;
pub const AKEYCODE_TV_TIMER_PROGRAMMING: c_int = 258;
pub const AKEYCODE_HELP: c_int = 259;
pub const AKEYCODE_NAVIGATE_PREVIOUS: c_int = 260;
pub const AKEYCODE_NAVIGATE_NEXT: c_int = 261;
pub const AKEYCODE_NAVIGATE_IN: c_int = 262;
pub const AKEYCODE_NAVIGATE_OUT: c_int = 263;
pub const AKEYCODE_STEM_PRIMARY: c_int = 264;
pub const AKEYCODE_STEM_1: c_int = 265;
pub const AKEYCODE_STEM_2: c_int = 266;
pub const AKEYCODE_STEM_3: c_int = 267;
pub const AKEYCODE_DPAD_UP_LEFT: c_int = 268;
pub const AKEYCODE_DPAD_DOWN_LEFT: c_int = 269;
pub const AKEYCODE_DPAD_UP_RIGHT: c_int = 270;
pub const AKEYCODE_DPAD_DOWN_RIGHT: c_int = 271;
pub const AKEYCODE_MEDIA_SKIP_FORWARD: c_int = 272;
pub const AKEYCODE_MEDIA_SKIP_BACKWARD: c_int = 273;
pub const AKEYCODE_MEDIA_STEP_FORWARD: c_int = 274;
pub const AKEYCODE_MEDIA_STEP_BACKWARD: c_int = 275;
pub const AKEYCODE_SOFT_SLEEP: c_int = 276;
pub const AKEYCODE_CUT: c_int = 277;
pub const AKEYCODE_COPY: c_int = 278;
pub const AKEYCODE_PASTE: c_int = 279;
pub const AKEYCODE_SYSTEM_NAVIGATION_UP: c_int = 280;
pub const AKEYCODE_SYSTEM_NAVIGATION_DOWN: c_int = 281;
pub const AKEYCODE_SYSTEM_NAVIGATION_LEFT: c_int = 282;
pub const AKEYCODE_SYSTEM_NAVIGATION_RIGHT: c_int = 283;
pub const AKEYCODE_ALL_APPS: c_int = 284;
pub const AKEYCODE_REFRESH: c_int = 285;
pub const AKEYCODE_THUMBS_UP: c_int = 286;
pub const AKEYCODE_THUMBS_DOWN: c_int = 287;
pub const AKEYCODE_PROFILE_SWITCH: c_int = 288;
pub const AKEYCODE_VIDEO_APP_1: c_int = 289;
pub const AKEYCODE_VIDEO_APP_2: c_int = 290;
pub const AKEYCODE_VIDEO_APP_3: c_int = 291;
pub const AKEYCODE_VIDEO_APP_4: c_int = 292;
pub const AKEYCODE_VIDEO_APP_5: c_int = 293;
pub const AKEYCODE_VIDEO_APP_6: c_int = 294;
pub const AKEYCODE_VIDEO_APP_7: c_int = 295;
pub const AKEYCODE_VIDEO_APP_8: c_int = 296;
pub const AKEYCODE_FEATURED_APP_1: c_int = 297;
pub const AKEYCODE_FEATURED_APP_2: c_int = 298;
pub const AKEYCODE_FEATURED_APP_3: c_int = 299;
pub const AKEYCODE_FEATURED_APP_4: c_int = 300;
pub const AKEYCODE_DEMO_APP_1: c_int = 301;
pub const AKEYCODE_DEMO_APP_2: c_int = 302;
pub const AKEYCODE_DEMO_APP_3: c_int = 303;
pub const AKEYCODE_DEMO_APP_4: c_int = 304;
pub const AKEYCODE_KEYBOARD_BACKLIGHT_DOWN: c_int = 305;
pub const AKEYCODE_KEYBOARD_BACKLIGHT_UP: c_int = 306;
pub const AKEYCODE_KEYBOARD_BACKLIGHT_TOGGLE: c_int = 307;
pub const AKEYCODE_STYLUS_BUTTON_PRIMARY: c_int = 308;
pub const AKEYCODE_STYLUS_BUTTON_SECONDARY: c_int = 309;
pub const AKEYCODE_STYLUS_BUTTON_TERTIARY: c_int = 310;
pub const AKEYCODE_STYLUS_BUTTON_TAIL: c_int = 311;
pub const AKEYCODE_RECENT_APPS: c_int = 312;
pub const AKEYCODE_MACRO_1: c_int = 313;
pub const AKEYCODE_MACRO_2: c_int = 314;
pub const AKEYCODE_MACRO_3: c_int = 315;
pub const AKEYCODE_MACRO_4: c_int = 316;
const enum_unnamed_3 = c_uint;
pub const struct_ALooper = opaque {
    pub const ALooper_acquire = __root.ALooper_acquire;
    pub const ALooper_release = __root.ALooper_release;
    pub const ALooper_wake = __root.ALooper_wake;
    pub const ALooper_addFd = __root.ALooper_addFd;
    pub const ALooper_removeFd = __root.ALooper_removeFd;
    pub const acquire = __root.ALooper_acquire;
    pub const release = __root.ALooper_release;
    pub const wake = __root.ALooper_wake;
    pub const addFd = __root.ALooper_addFd;
    pub const removeFd = __root.ALooper_removeFd;
};
pub const ALooper = struct_ALooper;
pub extern fn ALooper_forThread(...) ?*ALooper;
pub const ALOOPER_PREPARE_ALLOW_NON_CALLBACKS: c_int = 1;
const enum_unnamed_4 = c_uint;
pub extern fn ALooper_prepare(opts: c_int) ?*ALooper;
pub const ALOOPER_POLL_WAKE: c_int = -1;
pub const ALOOPER_POLL_CALLBACK: c_int = -2;
pub const ALOOPER_POLL_TIMEOUT: c_int = -3;
pub const ALOOPER_POLL_ERROR: c_int = -4;
const enum_unnamed_5 = c_int;
pub extern fn ALooper_acquire(looper: ?*ALooper) void;
pub extern fn ALooper_release(looper: ?*ALooper) void;
pub const ALOOPER_EVENT_INPUT: c_int = 1;
pub const ALOOPER_EVENT_OUTPUT: c_int = 2;
pub const ALOOPER_EVENT_ERROR: c_int = 4;
pub const ALOOPER_EVENT_HANGUP: c_int = 8;
pub const ALOOPER_EVENT_INVALID: c_int = 16;
const enum_unnamed_6 = c_uint;
pub const ALooper_callbackFunc = ?*const fn (fd: c_int, events: c_int, data: ?*anyopaque) callconv(.c) c_int;
pub extern fn ALooper_pollOnce(timeoutMillis: c_int, outFd: [*c]c_int, outEvents: [*c]c_int, outData: [*c]?*anyopaque) c_int;
pub extern fn ALooper_pollAll(timeoutMillis: c_int, outFd: [*c]c_int, outEvents: [*c]c_int, outData: [*c]?*anyopaque) c_int;
pub extern fn ALooper_wake(looper: ?*ALooper) void;
pub extern fn ALooper_addFd(looper: ?*ALooper, fd: c_int, ident: c_int, events: c_int, callback: ALooper_callbackFunc, data: ?*anyopaque) c_int;
pub extern fn ALooper_removeFd(looper: ?*ALooper, fd: c_int) c_int;
pub const AKEY_STATE_UNKNOWN: c_int = -1;
pub const AKEY_STATE_UP: c_int = 0;
pub const AKEY_STATE_DOWN: c_int = 1;
pub const AKEY_STATE_VIRTUAL: c_int = 2;
const enum_unnamed_7 = c_int;
pub const AMETA_NONE: c_int = 0;
pub const AMETA_ALT_ON: c_int = 2;
pub const AMETA_ALT_LEFT_ON: c_int = 16;
pub const AMETA_ALT_RIGHT_ON: c_int = 32;
pub const AMETA_SHIFT_ON: c_int = 1;
pub const AMETA_SHIFT_LEFT_ON: c_int = 64;
pub const AMETA_SHIFT_RIGHT_ON: c_int = 128;
pub const AMETA_SYM_ON: c_int = 4;
pub const AMETA_FUNCTION_ON: c_int = 8;
pub const AMETA_CTRL_ON: c_int = 4096;
pub const AMETA_CTRL_LEFT_ON: c_int = 8192;
pub const AMETA_CTRL_RIGHT_ON: c_int = 16384;
pub const AMETA_META_ON: c_int = 65536;
pub const AMETA_META_LEFT_ON: c_int = 131072;
pub const AMETA_META_RIGHT_ON: c_int = 262144;
pub const AMETA_CAPS_LOCK_ON: c_int = 1048576;
pub const AMETA_NUM_LOCK_ON: c_int = 2097152;
pub const AMETA_SCROLL_LOCK_ON: c_int = 4194304;
const enum_unnamed_8 = c_uint;
pub const struct_AInputEvent = opaque {
    pub const AInputEvent_getType = __root.AInputEvent_getType;
    pub const AInputEvent_getDeviceId = __root.AInputEvent_getDeviceId;
    pub const AInputEvent_getSource = __root.AInputEvent_getSource;
    pub const AInputEvent_release = __root.AInputEvent_release;
    pub const AKeyEvent_getAction = __root.AKeyEvent_getAction;
    pub const AKeyEvent_getFlags = __root.AKeyEvent_getFlags;
    pub const AKeyEvent_getKeyCode = __root.AKeyEvent_getKeyCode;
    pub const AKeyEvent_getScanCode = __root.AKeyEvent_getScanCode;
    pub const AKeyEvent_getMetaState = __root.AKeyEvent_getMetaState;
    pub const AKeyEvent_getRepeatCount = __root.AKeyEvent_getRepeatCount;
    pub const AKeyEvent_getDownTime = __root.AKeyEvent_getDownTime;
    pub const AKeyEvent_getEventTime = __root.AKeyEvent_getEventTime;
    pub const AMotionEvent_getAction = __root.AMotionEvent_getAction;
    pub const AMotionEvent_getFlags = __root.AMotionEvent_getFlags;
    pub const AMotionEvent_getMetaState = __root.AMotionEvent_getMetaState;
    pub const AMotionEvent_getButtonState = __root.AMotionEvent_getButtonState;
    pub const AMotionEvent_getEdgeFlags = __root.AMotionEvent_getEdgeFlags;
    pub const AMotionEvent_getDownTime = __root.AMotionEvent_getDownTime;
    pub const AMotionEvent_getEventTime = __root.AMotionEvent_getEventTime;
    pub const AMotionEvent_getXOffset = __root.AMotionEvent_getXOffset;
    pub const AMotionEvent_getYOffset = __root.AMotionEvent_getYOffset;
    pub const AMotionEvent_getXPrecision = __root.AMotionEvent_getXPrecision;
    pub const AMotionEvent_getYPrecision = __root.AMotionEvent_getYPrecision;
    pub const AMotionEvent_getPointerCount = __root.AMotionEvent_getPointerCount;
    pub const AMotionEvent_getPointerId = __root.AMotionEvent_getPointerId;
    pub const AMotionEvent_getToolType = __root.AMotionEvent_getToolType;
    pub const AMotionEvent_getRawX = __root.AMotionEvent_getRawX;
    pub const AMotionEvent_getRawY = __root.AMotionEvent_getRawY;
    pub const AMotionEvent_getX = __root.AMotionEvent_getX;
    pub const AMotionEvent_getY = __root.AMotionEvent_getY;
    pub const AMotionEvent_getPressure = __root.AMotionEvent_getPressure;
    pub const AMotionEvent_getSize = __root.AMotionEvent_getSize;
    pub const AMotionEvent_getTouchMajor = __root.AMotionEvent_getTouchMajor;
    pub const AMotionEvent_getTouchMinor = __root.AMotionEvent_getTouchMinor;
    pub const AMotionEvent_getToolMajor = __root.AMotionEvent_getToolMajor;
    pub const AMotionEvent_getToolMinor = __root.AMotionEvent_getToolMinor;
    pub const AMotionEvent_getOrientation = __root.AMotionEvent_getOrientation;
    pub const AMotionEvent_getAxisValue = __root.AMotionEvent_getAxisValue;
    pub const AMotionEvent_getHistorySize = __root.AMotionEvent_getHistorySize;
    pub const AMotionEvent_getHistoricalEventTime = __root.AMotionEvent_getHistoricalEventTime;
    pub const AMotionEvent_getHistoricalRawX = __root.AMotionEvent_getHistoricalRawX;
    pub const AMotionEvent_getHistoricalRawY = __root.AMotionEvent_getHistoricalRawY;
    pub const AMotionEvent_getHistoricalX = __root.AMotionEvent_getHistoricalX;
    pub const AMotionEvent_getHistoricalY = __root.AMotionEvent_getHistoricalY;
    pub const AMotionEvent_getHistoricalPressure = __root.AMotionEvent_getHistoricalPressure;
    pub const AMotionEvent_getHistoricalSize = __root.AMotionEvent_getHistoricalSize;
    pub const AMotionEvent_getHistoricalTouchMajor = __root.AMotionEvent_getHistoricalTouchMajor;
    pub const AMotionEvent_getHistoricalTouchMinor = __root.AMotionEvent_getHistoricalTouchMinor;
    pub const AMotionEvent_getHistoricalToolMajor = __root.AMotionEvent_getHistoricalToolMajor;
    pub const AMotionEvent_getHistoricalToolMinor = __root.AMotionEvent_getHistoricalToolMinor;
    pub const AMotionEvent_getHistoricalOrientation = __root.AMotionEvent_getHistoricalOrientation;
    pub const AMotionEvent_getHistoricalAxisValue = __root.AMotionEvent_getHistoricalAxisValue;
    pub const AMotionEvent_getActionButton = __root.AMotionEvent_getActionButton;
    pub const AMotionEvent_getClassification = __root.AMotionEvent_getClassification;
    pub const getType = __root.AInputEvent_getType;
    pub const getDeviceId = __root.AInputEvent_getDeviceId;
    pub const getSource = __root.AInputEvent_getSource;
    pub const release = __root.AInputEvent_release;
    pub const getAction = __root.AKeyEvent_getAction;
    pub const getFlags = __root.AKeyEvent_getFlags;
    pub const getKeyCode = __root.AKeyEvent_getKeyCode;
    pub const getScanCode = __root.AKeyEvent_getScanCode;
    pub const getMetaState = __root.AKeyEvent_getMetaState;
    pub const getRepeatCount = __root.AKeyEvent_getRepeatCount;
    pub const getDownTime = __root.AKeyEvent_getDownTime;
    pub const getEventTime = __root.AKeyEvent_getEventTime;
    pub const getButtonState = __root.AMotionEvent_getButtonState;
    pub const getEdgeFlags = __root.AMotionEvent_getEdgeFlags;
    pub const getXOffset = __root.AMotionEvent_getXOffset;
    pub const getYOffset = __root.AMotionEvent_getYOffset;
    pub const getXPrecision = __root.AMotionEvent_getXPrecision;
    pub const getYPrecision = __root.AMotionEvent_getYPrecision;
    pub const getPointerCount = __root.AMotionEvent_getPointerCount;
    pub const getPointerId = __root.AMotionEvent_getPointerId;
    pub const getToolType = __root.AMotionEvent_getToolType;
    pub const getRawX = __root.AMotionEvent_getRawX;
    pub const getRawY = __root.AMotionEvent_getRawY;
    pub const getX = __root.AMotionEvent_getX;
    pub const getY = __root.AMotionEvent_getY;
    pub const getPressure = __root.AMotionEvent_getPressure;
    pub const getSize = __root.AMotionEvent_getSize;
    pub const getTouchMajor = __root.AMotionEvent_getTouchMajor;
    pub const getTouchMinor = __root.AMotionEvent_getTouchMinor;
    pub const getToolMajor = __root.AMotionEvent_getToolMajor;
    pub const getToolMinor = __root.AMotionEvent_getToolMinor;
    pub const getOrientation = __root.AMotionEvent_getOrientation;
    pub const getAxisValue = __root.AMotionEvent_getAxisValue;
    pub const getHistorySize = __root.AMotionEvent_getHistorySize;
    pub const getHistoricalEventTime = __root.AMotionEvent_getHistoricalEventTime;
    pub const getHistoricalRawX = __root.AMotionEvent_getHistoricalRawX;
    pub const getHistoricalRawY = __root.AMotionEvent_getHistoricalRawY;
    pub const getHistoricalX = __root.AMotionEvent_getHistoricalX;
    pub const getHistoricalY = __root.AMotionEvent_getHistoricalY;
    pub const getHistoricalPressure = __root.AMotionEvent_getHistoricalPressure;
    pub const getHistoricalSize = __root.AMotionEvent_getHistoricalSize;
    pub const getHistoricalTouchMajor = __root.AMotionEvent_getHistoricalTouchMajor;
    pub const getHistoricalTouchMinor = __root.AMotionEvent_getHistoricalTouchMinor;
    pub const getHistoricalToolMajor = __root.AMotionEvent_getHistoricalToolMajor;
    pub const getHistoricalToolMinor = __root.AMotionEvent_getHistoricalToolMinor;
    pub const getHistoricalOrientation = __root.AMotionEvent_getHistoricalOrientation;
    pub const getHistoricalAxisValue = __root.AMotionEvent_getHistoricalAxisValue;
    pub const getActionButton = __root.AMotionEvent_getActionButton;
    pub const getClassification = __root.AMotionEvent_getClassification;
};
pub const AInputEvent = struct_AInputEvent;
pub const AINPUT_EVENT_TYPE_KEY: c_int = 1;
pub const AINPUT_EVENT_TYPE_MOTION: c_int = 2;
pub const AINPUT_EVENT_TYPE_FOCUS: c_int = 3;
pub const AINPUT_EVENT_TYPE_CAPTURE: c_int = 4;
pub const AINPUT_EVENT_TYPE_DRAG: c_int = 5;
pub const AINPUT_EVENT_TYPE_TOUCH_MODE: c_int = 6;
const enum_unnamed_9 = c_uint;
pub const AKEY_EVENT_ACTION_DOWN: c_int = 0;
pub const AKEY_EVENT_ACTION_UP: c_int = 1;
pub const AKEY_EVENT_ACTION_MULTIPLE: c_int = 2;
const enum_unnamed_10 = c_uint;
pub const AKEY_EVENT_FLAG_WOKE_HERE: c_int = 1;
pub const AKEY_EVENT_FLAG_SOFT_KEYBOARD: c_int = 2;
pub const AKEY_EVENT_FLAG_KEEP_TOUCH_MODE: c_int = 4;
pub const AKEY_EVENT_FLAG_FROM_SYSTEM: c_int = 8;
pub const AKEY_EVENT_FLAG_EDITOR_ACTION: c_int = 16;
pub const AKEY_EVENT_FLAG_CANCELED: c_int = 32;
pub const AKEY_EVENT_FLAG_VIRTUAL_HARD_KEY: c_int = 64;
pub const AKEY_EVENT_FLAG_LONG_PRESS: c_int = 128;
pub const AKEY_EVENT_FLAG_CANCELED_LONG_PRESS: c_int = 256;
pub const AKEY_EVENT_FLAG_TRACKING: c_int = 512;
pub const AKEY_EVENT_FLAG_FALLBACK: c_int = 1024;
const enum_unnamed_11 = c_uint;
pub const AMOTION_EVENT_ACTION_MASK: c_int = 255;
pub const AMOTION_EVENT_ACTION_POINTER_INDEX_MASK: c_int = 65280;
pub const AMOTION_EVENT_ACTION_DOWN: c_int = 0;
pub const AMOTION_EVENT_ACTION_UP: c_int = 1;
pub const AMOTION_EVENT_ACTION_MOVE: c_int = 2;
pub const AMOTION_EVENT_ACTION_CANCEL: c_int = 3;
pub const AMOTION_EVENT_ACTION_OUTSIDE: c_int = 4;
pub const AMOTION_EVENT_ACTION_POINTER_DOWN: c_int = 5;
pub const AMOTION_EVENT_ACTION_POINTER_UP: c_int = 6;
pub const AMOTION_EVENT_ACTION_HOVER_MOVE: c_int = 7;
pub const AMOTION_EVENT_ACTION_SCROLL: c_int = 8;
pub const AMOTION_EVENT_ACTION_HOVER_ENTER: c_int = 9;
pub const AMOTION_EVENT_ACTION_HOVER_EXIT: c_int = 10;
pub const AMOTION_EVENT_ACTION_BUTTON_PRESS: c_int = 11;
pub const AMOTION_EVENT_ACTION_BUTTON_RELEASE: c_int = 12;
const enum_unnamed_12 = c_uint;
pub const AMOTION_EVENT_FLAG_WINDOW_IS_OBSCURED: c_int = 1;
const enum_unnamed_13 = c_uint;
pub const AMOTION_EVENT_EDGE_FLAG_NONE: c_int = 0;
pub const AMOTION_EVENT_EDGE_FLAG_TOP: c_int = 1;
pub const AMOTION_EVENT_EDGE_FLAG_BOTTOM: c_int = 2;
pub const AMOTION_EVENT_EDGE_FLAG_LEFT: c_int = 4;
pub const AMOTION_EVENT_EDGE_FLAG_RIGHT: c_int = 8;
const enum_unnamed_14 = c_uint;
pub const AMOTION_EVENT_AXIS_X: c_int = 0;
pub const AMOTION_EVENT_AXIS_Y: c_int = 1;
pub const AMOTION_EVENT_AXIS_PRESSURE: c_int = 2;
pub const AMOTION_EVENT_AXIS_SIZE: c_int = 3;
pub const AMOTION_EVENT_AXIS_TOUCH_MAJOR: c_int = 4;
pub const AMOTION_EVENT_AXIS_TOUCH_MINOR: c_int = 5;
pub const AMOTION_EVENT_AXIS_TOOL_MAJOR: c_int = 6;
pub const AMOTION_EVENT_AXIS_TOOL_MINOR: c_int = 7;
pub const AMOTION_EVENT_AXIS_ORIENTATION: c_int = 8;
pub const AMOTION_EVENT_AXIS_VSCROLL: c_int = 9;
pub const AMOTION_EVENT_AXIS_HSCROLL: c_int = 10;
pub const AMOTION_EVENT_AXIS_Z: c_int = 11;
pub const AMOTION_EVENT_AXIS_RX: c_int = 12;
pub const AMOTION_EVENT_AXIS_RY: c_int = 13;
pub const AMOTION_EVENT_AXIS_RZ: c_int = 14;
pub const AMOTION_EVENT_AXIS_HAT_X: c_int = 15;
pub const AMOTION_EVENT_AXIS_HAT_Y: c_int = 16;
pub const AMOTION_EVENT_AXIS_LTRIGGER: c_int = 17;
pub const AMOTION_EVENT_AXIS_RTRIGGER: c_int = 18;
pub const AMOTION_EVENT_AXIS_THROTTLE: c_int = 19;
pub const AMOTION_EVENT_AXIS_RUDDER: c_int = 20;
pub const AMOTION_EVENT_AXIS_WHEEL: c_int = 21;
pub const AMOTION_EVENT_AXIS_GAS: c_int = 22;
pub const AMOTION_EVENT_AXIS_BRAKE: c_int = 23;
pub const AMOTION_EVENT_AXIS_DISTANCE: c_int = 24;
pub const AMOTION_EVENT_AXIS_TILT: c_int = 25;
pub const AMOTION_EVENT_AXIS_SCROLL: c_int = 26;
pub const AMOTION_EVENT_AXIS_RELATIVE_X: c_int = 27;
pub const AMOTION_EVENT_AXIS_RELATIVE_Y: c_int = 28;
pub const AMOTION_EVENT_AXIS_GENERIC_1: c_int = 32;
pub const AMOTION_EVENT_AXIS_GENERIC_2: c_int = 33;
pub const AMOTION_EVENT_AXIS_GENERIC_3: c_int = 34;
pub const AMOTION_EVENT_AXIS_GENERIC_4: c_int = 35;
pub const AMOTION_EVENT_AXIS_GENERIC_5: c_int = 36;
pub const AMOTION_EVENT_AXIS_GENERIC_6: c_int = 37;
pub const AMOTION_EVENT_AXIS_GENERIC_7: c_int = 38;
pub const AMOTION_EVENT_AXIS_GENERIC_8: c_int = 39;
pub const AMOTION_EVENT_AXIS_GENERIC_9: c_int = 40;
pub const AMOTION_EVENT_AXIS_GENERIC_10: c_int = 41;
pub const AMOTION_EVENT_AXIS_GENERIC_11: c_int = 42;
pub const AMOTION_EVENT_AXIS_GENERIC_12: c_int = 43;
pub const AMOTION_EVENT_AXIS_GENERIC_13: c_int = 44;
pub const AMOTION_EVENT_AXIS_GENERIC_14: c_int = 45;
pub const AMOTION_EVENT_AXIS_GENERIC_15: c_int = 46;
pub const AMOTION_EVENT_AXIS_GENERIC_16: c_int = 47;
pub const AMOTION_EVENT_AXIS_GESTURE_X_OFFSET: c_int = 48;
pub const AMOTION_EVENT_AXIS_GESTURE_Y_OFFSET: c_int = 49;
pub const AMOTION_EVENT_AXIS_GESTURE_SCROLL_X_DISTANCE: c_int = 50;
pub const AMOTION_EVENT_AXIS_GESTURE_SCROLL_Y_DISTANCE: c_int = 51;
pub const AMOTION_EVENT_AXIS_GESTURE_PINCH_SCALE_FACTOR: c_int = 52;
pub const AMOTION_EVENT_AXIS_GESTURE_SWIPE_FINGER_COUNT: c_int = 53;
pub const AMOTION_EVENT_MAXIMUM_VALID_AXIS_VALUE: c_int = 53;
const enum_unnamed_15 = c_uint;
pub const AMOTION_EVENT_BUTTON_PRIMARY: c_int = 1;
pub const AMOTION_EVENT_BUTTON_SECONDARY: c_int = 2;
pub const AMOTION_EVENT_BUTTON_TERTIARY: c_int = 4;
pub const AMOTION_EVENT_BUTTON_BACK: c_int = 8;
pub const AMOTION_EVENT_BUTTON_FORWARD: c_int = 16;
pub const AMOTION_EVENT_BUTTON_STYLUS_PRIMARY: c_int = 32;
pub const AMOTION_EVENT_BUTTON_STYLUS_SECONDARY: c_int = 64;
const enum_unnamed_16 = c_uint;
pub const AMOTION_EVENT_TOOL_TYPE_UNKNOWN: c_int = 0;
pub const AMOTION_EVENT_TOOL_TYPE_FINGER: c_int = 1;
pub const AMOTION_EVENT_TOOL_TYPE_STYLUS: c_int = 2;
pub const AMOTION_EVENT_TOOL_TYPE_MOUSE: c_int = 3;
pub const AMOTION_EVENT_TOOL_TYPE_ERASER: c_int = 4;
pub const AMOTION_EVENT_TOOL_TYPE_PALM: c_int = 5;
const enum_unnamed_17 = c_uint;
pub const AMOTION_EVENT_CLASSIFICATION_NONE: u32 = 0;
pub const AMOTION_EVENT_CLASSIFICATION_AMBIGUOUS_GESTURE: u32 = 1;
pub const AMOTION_EVENT_CLASSIFICATION_DEEP_PRESS: u32 = 2;
pub const AMOTION_EVENT_CLASSIFICATION_TWO_FINGER_SWIPE: u32 = 3;
pub const AMOTION_EVENT_CLASSIFICATION_MULTI_FINGER_SWIPE: u32 = 4;
pub const AMOTION_EVENT_CLASSIFICATION_PINCH: u32 = 5;
pub const enum_AMotionClassification = u32;
pub const AINPUT_SOURCE_CLASS_MASK: c_int = 255;
pub const AINPUT_SOURCE_CLASS_NONE: c_int = 0;
pub const AINPUT_SOURCE_CLASS_BUTTON: c_int = 1;
pub const AINPUT_SOURCE_CLASS_POINTER: c_int = 2;
pub const AINPUT_SOURCE_CLASS_NAVIGATION: c_int = 4;
pub const AINPUT_SOURCE_CLASS_POSITION: c_int = 8;
pub const AINPUT_SOURCE_CLASS_JOYSTICK: c_int = 16;
const enum_unnamed_18 = c_uint;
pub const AINPUT_SOURCE_UNKNOWN: c_uint = 0;
pub const AINPUT_SOURCE_KEYBOARD: c_uint = 257;
pub const AINPUT_SOURCE_DPAD: c_uint = 513;
pub const AINPUT_SOURCE_GAMEPAD: c_uint = 1025;
pub const AINPUT_SOURCE_TOUCHSCREEN: c_uint = 4098;
pub const AINPUT_SOURCE_MOUSE: c_uint = 8194;
pub const AINPUT_SOURCE_STYLUS: c_uint = 16386;
pub const AINPUT_SOURCE_BLUETOOTH_STYLUS: c_uint = 49154;
pub const AINPUT_SOURCE_TRACKBALL: c_uint = 65540;
pub const AINPUT_SOURCE_MOUSE_RELATIVE: c_uint = 131076;
pub const AINPUT_SOURCE_TOUCHPAD: c_uint = 1048584;
pub const AINPUT_SOURCE_TOUCH_NAVIGATION: c_uint = 2097152;
pub const AINPUT_SOURCE_JOYSTICK: c_uint = 16777232;
pub const AINPUT_SOURCE_HDMI: c_uint = 33554433;
pub const AINPUT_SOURCE_SENSOR: c_uint = 67108864;
pub const AINPUT_SOURCE_ROTARY_ENCODER: c_uint = 4194304;
pub const AINPUT_SOURCE_ANY: c_uint = 4294967040;
const enum_unnamed_19 = c_uint;
pub const AINPUT_KEYBOARD_TYPE_NONE: c_int = 0;
pub const AINPUT_KEYBOARD_TYPE_NON_ALPHABETIC: c_int = 1;
pub const AINPUT_KEYBOARD_TYPE_ALPHABETIC: c_int = 2;
const enum_unnamed_20 = c_uint;
pub const AINPUT_MOTION_RANGE_X: c_int = 0;
pub const AINPUT_MOTION_RANGE_Y: c_int = 1;
pub const AINPUT_MOTION_RANGE_PRESSURE: c_int = 2;
pub const AINPUT_MOTION_RANGE_SIZE: c_int = 3;
pub const AINPUT_MOTION_RANGE_TOUCH_MAJOR: c_int = 4;
pub const AINPUT_MOTION_RANGE_TOUCH_MINOR: c_int = 5;
pub const AINPUT_MOTION_RANGE_TOOL_MAJOR: c_int = 6;
pub const AINPUT_MOTION_RANGE_TOOL_MINOR: c_int = 7;
pub const AINPUT_MOTION_RANGE_ORIENTATION: c_int = 8;
const enum_unnamed_21 = c_uint;
pub extern fn AInputEvent_getType(event: ?*const AInputEvent) i32;
pub extern fn AInputEvent_getDeviceId(event: ?*const AInputEvent) i32;
pub extern fn AInputEvent_getSource(event: ?*const AInputEvent) i32;
pub extern fn AInputEvent_release(event: ?*const AInputEvent) void;
pub extern fn AKeyEvent_getAction(key_event: ?*const AInputEvent) i32;
pub extern fn AKeyEvent_getFlags(key_event: ?*const AInputEvent) i32;
pub extern fn AKeyEvent_getKeyCode(key_event: ?*const AInputEvent) i32;
pub extern fn AKeyEvent_getScanCode(key_event: ?*const AInputEvent) i32;
pub extern fn AKeyEvent_getMetaState(key_event: ?*const AInputEvent) i32;
pub extern fn AKeyEvent_getRepeatCount(key_event: ?*const AInputEvent) i32;
pub extern fn AKeyEvent_getDownTime(key_event: ?*const AInputEvent) i64;
pub extern fn AKeyEvent_getEventTime(key_event: ?*const AInputEvent) i64;
pub extern fn AKeyEvent_fromJava(env: [*c]JNIEnv, keyEvent: jobject) ?*const AInputEvent;
pub extern fn AMotionEvent_getAction(motion_event: ?*const AInputEvent) i32;
pub extern fn AMotionEvent_getFlags(motion_event: ?*const AInputEvent) i32;
pub extern fn AMotionEvent_getMetaState(motion_event: ?*const AInputEvent) i32;
pub extern fn AMotionEvent_getButtonState(motion_event: ?*const AInputEvent) i32;
pub extern fn AMotionEvent_getEdgeFlags(motion_event: ?*const AInputEvent) i32;
pub extern fn AMotionEvent_getDownTime(motion_event: ?*const AInputEvent) i64;
pub extern fn AMotionEvent_getEventTime(motion_event: ?*const AInputEvent) i64;
pub extern fn AMotionEvent_getXOffset(motion_event: ?*const AInputEvent) f32;
pub extern fn AMotionEvent_getYOffset(motion_event: ?*const AInputEvent) f32;
pub extern fn AMotionEvent_getXPrecision(motion_event: ?*const AInputEvent) f32;
pub extern fn AMotionEvent_getYPrecision(motion_event: ?*const AInputEvent) f32;
pub extern fn AMotionEvent_getPointerCount(motion_event: ?*const AInputEvent) usize;
pub extern fn AMotionEvent_getPointerId(motion_event: ?*const AInputEvent, pointer_index: usize) i32;
pub extern fn AMotionEvent_getToolType(motion_event: ?*const AInputEvent, pointer_index: usize) i32;
pub extern fn AMotionEvent_getRawX(motion_event: ?*const AInputEvent, pointer_index: usize) f32;
pub extern fn AMotionEvent_getRawY(motion_event: ?*const AInputEvent, pointer_index: usize) f32;
pub extern fn AMotionEvent_getX(motion_event: ?*const AInputEvent, pointer_index: usize) f32;
pub extern fn AMotionEvent_getY(motion_event: ?*const AInputEvent, pointer_index: usize) f32;
pub extern fn AMotionEvent_getPressure(motion_event: ?*const AInputEvent, pointer_index: usize) f32;
pub extern fn AMotionEvent_getSize(motion_event: ?*const AInputEvent, pointer_index: usize) f32;
pub extern fn AMotionEvent_getTouchMajor(motion_event: ?*const AInputEvent, pointer_index: usize) f32;
pub extern fn AMotionEvent_getTouchMinor(motion_event: ?*const AInputEvent, pointer_index: usize) f32;
pub extern fn AMotionEvent_getToolMajor(motion_event: ?*const AInputEvent, pointer_index: usize) f32;
pub extern fn AMotionEvent_getToolMinor(motion_event: ?*const AInputEvent, pointer_index: usize) f32;
pub extern fn AMotionEvent_getOrientation(motion_event: ?*const AInputEvent, pointer_index: usize) f32;
pub extern fn AMotionEvent_getAxisValue(motion_event: ?*const AInputEvent, axis: i32, pointer_index: usize) f32;
pub extern fn AMotionEvent_getHistorySize(motion_event: ?*const AInputEvent) usize;
pub extern fn AMotionEvent_getHistoricalEventTime(motion_event: ?*const AInputEvent, history_index: usize) i64;
pub extern fn AMotionEvent_getHistoricalRawX(motion_event: ?*const AInputEvent, pointer_index: usize, history_index: usize) f32;
pub extern fn AMotionEvent_getHistoricalRawY(motion_event: ?*const AInputEvent, pointer_index: usize, history_index: usize) f32;
pub extern fn AMotionEvent_getHistoricalX(motion_event: ?*const AInputEvent, pointer_index: usize, history_index: usize) f32;
pub extern fn AMotionEvent_getHistoricalY(motion_event: ?*const AInputEvent, pointer_index: usize, history_index: usize) f32;
pub extern fn AMotionEvent_getHistoricalPressure(motion_event: ?*const AInputEvent, pointer_index: usize, history_index: usize) f32;
pub extern fn AMotionEvent_getHistoricalSize(motion_event: ?*const AInputEvent, pointer_index: usize, history_index: usize) f32;
pub extern fn AMotionEvent_getHistoricalTouchMajor(motion_event: ?*const AInputEvent, pointer_index: usize, history_index: usize) f32;
pub extern fn AMotionEvent_getHistoricalTouchMinor(motion_event: ?*const AInputEvent, pointer_index: usize, history_index: usize) f32;
pub extern fn AMotionEvent_getHistoricalToolMajor(motion_event: ?*const AInputEvent, pointer_index: usize, history_index: usize) f32;
pub extern fn AMotionEvent_getHistoricalToolMinor(motion_event: ?*const AInputEvent, pointer_index: usize, history_index: usize) f32;
pub extern fn AMotionEvent_getHistoricalOrientation(motion_event: ?*const AInputEvent, pointer_index: usize, history_index: usize) f32;
pub extern fn AMotionEvent_getHistoricalAxisValue(motion_event: ?*const AInputEvent, axis: i32, pointer_index: usize, history_index: usize) f32;
pub extern fn AMotionEvent_getActionButton(motion_event: ?*const AInputEvent) i32;
pub extern fn AMotionEvent_getClassification(motion_event: ?*const AInputEvent) i32;
pub extern fn AMotionEvent_fromJava(env: [*c]JNIEnv, motionEvent: jobject) ?*const AInputEvent;
pub const struct_AInputQueue = opaque {
    pub const AInputQueue_attachLooper = __root.AInputQueue_attachLooper;
    pub const AInputQueue_detachLooper = __root.AInputQueue_detachLooper;
    pub const AInputQueue_hasEvents = __root.AInputQueue_hasEvents;
    pub const AInputQueue_getEvent = __root.AInputQueue_getEvent;
    pub const AInputQueue_preDispatchEvent = __root.AInputQueue_preDispatchEvent;
    pub const AInputQueue_finishEvent = __root.AInputQueue_finishEvent;
    pub const attachLooper = __root.AInputQueue_attachLooper;
    pub const detachLooper = __root.AInputQueue_detachLooper;
    pub const hasEvents = __root.AInputQueue_hasEvents;
    pub const getEvent = __root.AInputQueue_getEvent;
    pub const preDispatchEvent = __root.AInputQueue_preDispatchEvent;
    pub const finishEvent = __root.AInputQueue_finishEvent;
};
pub const AInputQueue = struct_AInputQueue;
pub extern fn AInputQueue_attachLooper(queue: ?*AInputQueue, looper: ?*ALooper, ident: c_int, callback: ALooper_callbackFunc, data: ?*anyopaque) void;
pub extern fn AInputQueue_detachLooper(queue: ?*AInputQueue) void;
pub extern fn AInputQueue_hasEvents(queue: ?*AInputQueue) i32;
pub extern fn AInputQueue_getEvent(queue: ?*AInputQueue, outEvent: [*c]?*AInputEvent) i32;
pub extern fn AInputQueue_preDispatchEvent(queue: ?*AInputQueue, event: ?*AInputEvent) i32;
pub extern fn AInputQueue_finishEvent(queue: ?*AInputQueue, event: ?*AInputEvent, handled: c_int) void;
pub extern fn AInputQueue_fromJava(env: [*c]JNIEnv, inputQueue: jobject) ?*AInputQueue;
pub const imaxdiv_t = extern struct {
    quot: intmax_t = 0,
    rem: intmax_t = 0,
};
pub extern fn imaxabs(__i: intmax_t) intmax_t;
pub extern fn imaxdiv(__numerator: intmax_t, __denominator: intmax_t) imaxdiv_t;
pub extern fn strtoimax(__s: [*c]const u8, __end_ptr: [*c][*c]u8, __base: c_int) intmax_t;
pub extern fn strtoumax(__s: [*c]const u8, __end_ptr: [*c][*c]u8, __base: c_int) uintmax_t;
pub extern fn wcstoimax(__s: [*c]const wchar_t, __end_ptr: [*c][*c]wchar_t, __base: c_int) intmax_t;
pub extern fn wcstoumax(__s: [*c]const wchar_t, __end_ptr: [*c][*c]wchar_t, __base: c_int) uintmax_t;
pub const ADATASPACE_UNKNOWN: c_int = 0;
pub const STANDARD_MASK: c_int = 4128768;
pub const STANDARD_UNSPECIFIED: c_int = 0;
pub const STANDARD_BT709: c_int = 65536;
pub const STANDARD_BT601_625: c_int = 131072;
pub const STANDARD_BT601_625_UNADJUSTED: c_int = 196608;
pub const STANDARD_BT601_525: c_int = 262144;
pub const STANDARD_BT601_525_UNADJUSTED: c_int = 327680;
pub const STANDARD_BT2020: c_int = 393216;
pub const STANDARD_BT2020_CONSTANT_LUMINANCE: c_int = 458752;
pub const STANDARD_BT470M: c_int = 524288;
pub const STANDARD_FILM: c_int = 589824;
pub const STANDARD_DCI_P3: c_int = 655360;
pub const STANDARD_ADOBE_RGB: c_int = 720896;
pub const TRANSFER_MASK: c_int = 130023424;
pub const TRANSFER_UNSPECIFIED: c_int = 0;
pub const TRANSFER_LINEAR: c_int = 4194304;
pub const TRANSFER_SRGB: c_int = 8388608;
pub const TRANSFER_SMPTE_170M: c_int = 12582912;
pub const TRANSFER_GAMMA2_2: c_int = 16777216;
pub const TRANSFER_GAMMA2_6: c_int = 20971520;
pub const TRANSFER_GAMMA2_8: c_int = 25165824;
pub const TRANSFER_ST2084: c_int = 29360128;
pub const TRANSFER_HLG: c_int = 33554432;
pub const RANGE_MASK: c_int = 939524096;
pub const RANGE_UNSPECIFIED: c_int = 0;
pub const RANGE_FULL: c_int = 134217728;
pub const RANGE_LIMITED: c_int = 268435456;
pub const RANGE_EXTENDED: c_int = 402653184;
pub const ADATASPACE_SCRGB_LINEAR: c_int = 406913024;
pub const ADATASPACE_SRGB: c_int = 142671872;
pub const ADATASPACE_SCRGB: c_int = 411107328;
pub const ADATASPACE_DISPLAY_P3: c_int = 143261696;
pub const ADATASPACE_BT2020_PQ: c_int = 163971072;
pub const ADATASPACE_BT2020_ITU_PQ: c_int = 298188800;
pub const ADATASPACE_ADOBE_RGB: c_int = 151715840;
pub const ADATASPACE_JFIF: c_int = 146931712;
pub const ADATASPACE_BT601_625: c_int = 281149440;
pub const ADATASPACE_BT601_525: c_int = 281280512;
pub const ADATASPACE_BT2020: c_int = 147193856;
pub const ADATASPACE_BT709: c_int = 281083904;
pub const ADATASPACE_DCI_P3: c_int = 155844608;
pub const ADATASPACE_SRGB_LINEAR: c_int = 138477568;
pub const ADATASPACE_BT2020_HLG: c_int = 168165376;
pub const ADATASPACE_BT2020_ITU_HLG: c_int = 302383104;
pub const ADATASPACE_DEPTH: c_int = 4096;
pub const ADATASPACE_DYNAMIC_DEPTH: c_int = 4098;
pub const enum_ADataSpace = i32;
pub const struct_ARect = extern struct {
    left: i32 = 0,
    top: i32 = 0,
    right: i32 = 0,
    bottom: i32 = 0,
};
pub const ARect = struct_ARect;
pub const AHARDWAREBUFFER_FORMAT_R8G8B8A8_UNORM: c_int = 1;
pub const AHARDWAREBUFFER_FORMAT_R8G8B8X8_UNORM: c_int = 2;
pub const AHARDWAREBUFFER_FORMAT_R8G8B8_UNORM: c_int = 3;
pub const AHARDWAREBUFFER_FORMAT_R5G6B5_UNORM: c_int = 4;
pub const AHARDWAREBUFFER_FORMAT_R16G16B16A16_FLOAT: c_int = 22;
pub const AHARDWAREBUFFER_FORMAT_R10G10B10A2_UNORM: c_int = 43;
pub const AHARDWAREBUFFER_FORMAT_BLOB: c_int = 33;
pub const AHARDWAREBUFFER_FORMAT_D16_UNORM: c_int = 48;
pub const AHARDWAREBUFFER_FORMAT_D24_UNORM: c_int = 49;
pub const AHARDWAREBUFFER_FORMAT_D24_UNORM_S8_UINT: c_int = 50;
pub const AHARDWAREBUFFER_FORMAT_D32_FLOAT: c_int = 51;
pub const AHARDWAREBUFFER_FORMAT_D32_FLOAT_S8_UINT: c_int = 52;
pub const AHARDWAREBUFFER_FORMAT_S8_UINT: c_int = 53;
pub const AHARDWAREBUFFER_FORMAT_Y8Cb8Cr8_420: c_int = 35;
pub const AHARDWAREBUFFER_FORMAT_YCbCr_P010: c_int = 54;
pub const AHARDWAREBUFFER_FORMAT_R8_UNORM: c_int = 56;
pub const AHARDWAREBUFFER_FORMAT_R16_UINT: c_int = 57;
pub const AHARDWAREBUFFER_FORMAT_R16G16_UINT: c_int = 58;
pub const AHARDWAREBUFFER_FORMAT_R10G10B10A10_UNORM: c_int = 59;
pub const enum_AHardwareBuffer_Format = c_uint;
pub const AHARDWAREBUFFER_USAGE_CPU_READ_NEVER: c_ulong = 0;
pub const AHARDWAREBUFFER_USAGE_CPU_READ_RARELY: c_ulong = 2;
pub const AHARDWAREBUFFER_USAGE_CPU_READ_OFTEN: c_ulong = 3;
pub const AHARDWAREBUFFER_USAGE_CPU_READ_MASK: c_ulong = 15;
pub const AHARDWAREBUFFER_USAGE_CPU_WRITE_NEVER: c_ulong = 0;
pub const AHARDWAREBUFFER_USAGE_CPU_WRITE_RARELY: c_ulong = 32;
pub const AHARDWAREBUFFER_USAGE_CPU_WRITE_OFTEN: c_ulong = 48;
pub const AHARDWAREBUFFER_USAGE_CPU_WRITE_MASK: c_ulong = 240;
pub const AHARDWAREBUFFER_USAGE_GPU_SAMPLED_IMAGE: c_ulong = 256;
pub const AHARDWAREBUFFER_USAGE_GPU_FRAMEBUFFER: c_ulong = 512;
pub const AHARDWAREBUFFER_USAGE_GPU_COLOR_OUTPUT: c_ulong = 512;
pub const AHARDWAREBUFFER_USAGE_COMPOSER_OVERLAY: c_ulong = 2048;
pub const AHARDWAREBUFFER_USAGE_PROTECTED_CONTENT: c_ulong = 16384;
pub const AHARDWAREBUFFER_USAGE_VIDEO_ENCODE: c_ulong = 65536;
pub const AHARDWAREBUFFER_USAGE_SENSOR_DIRECT_DATA: c_ulong = 8388608;
pub const AHARDWAREBUFFER_USAGE_GPU_DATA_BUFFER: c_ulong = 16777216;
pub const AHARDWAREBUFFER_USAGE_GPU_CUBE_MAP: c_ulong = 33554432;
pub const AHARDWAREBUFFER_USAGE_GPU_MIPMAP_COMPLETE: c_ulong = 67108864;
pub const AHARDWAREBUFFER_USAGE_FRONT_BUFFER: c_ulong = 4294967296;
pub const AHARDWAREBUFFER_USAGE_VENDOR_0: c_ulong = 268435456;
pub const AHARDWAREBUFFER_USAGE_VENDOR_1: c_ulong = 536870912;
pub const AHARDWAREBUFFER_USAGE_VENDOR_2: c_ulong = 1073741824;
pub const AHARDWAREBUFFER_USAGE_VENDOR_3: c_ulong = 2147483648;
pub const AHARDWAREBUFFER_USAGE_VENDOR_4: c_ulong = 281474976710656;
pub const AHARDWAREBUFFER_USAGE_VENDOR_5: c_ulong = 562949953421312;
pub const AHARDWAREBUFFER_USAGE_VENDOR_6: c_ulong = 1125899906842624;
pub const AHARDWAREBUFFER_USAGE_VENDOR_7: c_ulong = 2251799813685248;
pub const AHARDWAREBUFFER_USAGE_VENDOR_8: c_ulong = 4503599627370496;
pub const AHARDWAREBUFFER_USAGE_VENDOR_9: c_ulong = 9007199254740992;
pub const AHARDWAREBUFFER_USAGE_VENDOR_10: c_ulong = 18014398509481984;
pub const AHARDWAREBUFFER_USAGE_VENDOR_11: c_ulong = 36028797018963968;
pub const AHARDWAREBUFFER_USAGE_VENDOR_12: c_ulong = 72057594037927936;
pub const AHARDWAREBUFFER_USAGE_VENDOR_13: c_ulong = 144115188075855872;
pub const AHARDWAREBUFFER_USAGE_VENDOR_14: c_ulong = 288230376151711744;
pub const AHARDWAREBUFFER_USAGE_VENDOR_15: c_ulong = 576460752303423488;
pub const AHARDWAREBUFFER_USAGE_VENDOR_16: c_ulong = 1152921504606846976;
pub const AHARDWAREBUFFER_USAGE_VENDOR_17: c_ulong = 2305843009213693952;
pub const AHARDWAREBUFFER_USAGE_VENDOR_18: c_ulong = 4611686018427387904;
pub const AHARDWAREBUFFER_USAGE_VENDOR_19: c_ulong = 9223372036854775808;
pub const enum_AHardwareBuffer_UsageFlags = c_ulong;
pub const struct_AHardwareBuffer_Desc = extern struct {
    width: u32 = 0,
    height: u32 = 0,
    layers: u32 = 0,
    format: u32 = 0,
    usage: u64 = 0,
    stride: u32 = 0,
    rfu0: u32 = 0,
    rfu1: u64 = 0,
    pub const AHardwareBuffer_allocate = __root.AHardwareBuffer_allocate;
    pub const AHardwareBuffer_isSupported = __root.AHardwareBuffer_isSupported;
    pub const allocate = __root.AHardwareBuffer_allocate;
    pub const isSupported = __root.AHardwareBuffer_isSupported;
};
pub const AHardwareBuffer_Desc = struct_AHardwareBuffer_Desc;
pub const struct_AHardwareBuffer_Plane = extern struct {
    data: ?*anyopaque = null,
    pixelStride: u32 = 0,
    rowStride: u32 = 0,
};
pub const AHardwareBuffer_Plane = struct_AHardwareBuffer_Plane;
pub const struct_AHardwareBuffer_Planes = extern struct {
    planeCount: u32 = 0,
    planes: [4]AHardwareBuffer_Plane = @import("std").mem.zeroes([4]AHardwareBuffer_Plane),
};
pub const AHardwareBuffer_Planes = struct_AHardwareBuffer_Planes;
pub const struct_AHardwareBuffer = opaque {
    pub const AHardwareBuffer_acquire = __root.AHardwareBuffer_acquire;
    pub const AHardwareBuffer_release = __root.AHardwareBuffer_release;
    pub const AHardwareBuffer_describe = __root.AHardwareBuffer_describe;
    pub const AHardwareBuffer_lock = __root.AHardwareBuffer_lock;
    pub const AHardwareBuffer_unlock = __root.AHardwareBuffer_unlock;
    pub const AHardwareBuffer_sendHandleToUnixSocket = __root.AHardwareBuffer_sendHandleToUnixSocket;
    pub const AHardwareBuffer_lockPlanes = __root.AHardwareBuffer_lockPlanes;
    pub const AHardwareBuffer_lockAndGetInfo = __root.AHardwareBuffer_lockAndGetInfo;
    pub const AHardwareBuffer_getId = __root.AHardwareBuffer_getId;
    pub const acquire = __root.AHardwareBuffer_acquire;
    pub const release = __root.AHardwareBuffer_release;
    pub const describe = __root.AHardwareBuffer_describe;
    pub const lock = __root.AHardwareBuffer_lock;
    pub const unlock = __root.AHardwareBuffer_unlock;
    pub const sendHandleToUnixSocket = __root.AHardwareBuffer_sendHandleToUnixSocket;
    pub const lockPlanes = __root.AHardwareBuffer_lockPlanes;
    pub const lockAndGetInfo = __root.AHardwareBuffer_lockAndGetInfo;
    pub const getId = __root.AHardwareBuffer_getId;
};
pub const AHardwareBuffer = struct_AHardwareBuffer;
pub extern fn AHardwareBuffer_allocate(desc: [*c]const AHardwareBuffer_Desc, outBuffer: [*c]?*AHardwareBuffer) c_int;
pub extern fn AHardwareBuffer_acquire(buffer: ?*AHardwareBuffer) void;
pub extern fn AHardwareBuffer_release(buffer: ?*AHardwareBuffer) void;
pub extern fn AHardwareBuffer_describe(buffer: ?*const AHardwareBuffer, outDesc: [*c]AHardwareBuffer_Desc) void;
pub extern fn AHardwareBuffer_lock(buffer: ?*AHardwareBuffer, usage: u64, fence: i32, rect: [*c]const ARect, outVirtualAddress: [*c]?*anyopaque) c_int;
pub extern fn AHardwareBuffer_unlock(buffer: ?*AHardwareBuffer, fence: [*c]i32) c_int;
pub extern fn AHardwareBuffer_sendHandleToUnixSocket(buffer: ?*const AHardwareBuffer, socketFd: c_int) c_int;
pub extern fn AHardwareBuffer_recvHandleFromUnixSocket(socketFd: c_int, outBuffer: [*c]?*AHardwareBuffer) c_int;
pub extern fn AHardwareBuffer_lockPlanes(buffer: ?*AHardwareBuffer, usage: u64, fence: i32, rect: [*c]const ARect, outPlanes: [*c]AHardwareBuffer_Planes) c_int;
pub extern fn AHardwareBuffer_isSupported(desc: [*c]const AHardwareBuffer_Desc) c_int;
pub extern fn AHardwareBuffer_lockAndGetInfo(buffer: ?*AHardwareBuffer, usage: u64, fence: i32, rect: [*c]const ARect, outVirtualAddress: [*c]?*anyopaque, outBytesPerPixel: [*c]i32, outBytesPerStride: [*c]i32) c_int;
pub extern fn AHardwareBuffer_getId(buffer: ?*const AHardwareBuffer, outId: [*c]u64) c_int;
pub const WINDOW_FORMAT_RGBA_8888: c_int = 1;
pub const WINDOW_FORMAT_RGBX_8888: c_int = 2;
pub const WINDOW_FORMAT_RGB_565: c_int = 4;
pub const enum_ANativeWindow_LegacyFormat = c_uint;
pub const ANATIVEWINDOW_TRANSFORM_IDENTITY: c_int = 0;
pub const ANATIVEWINDOW_TRANSFORM_MIRROR_HORIZONTAL: c_int = 1;
pub const ANATIVEWINDOW_TRANSFORM_MIRROR_VERTICAL: c_int = 2;
pub const ANATIVEWINDOW_TRANSFORM_ROTATE_90: c_int = 4;
pub const ANATIVEWINDOW_TRANSFORM_ROTATE_180: c_int = 3;
pub const ANATIVEWINDOW_TRANSFORM_ROTATE_270: c_int = 7;
pub const enum_ANativeWindowTransform = c_uint;
pub const struct_ANativeWindow = opaque {
    pub const ANativeWindow_acquire = __root.ANativeWindow_acquire;
    pub const ANativeWindow_release = __root.ANativeWindow_release;
    pub const ANativeWindow_getWidth = __root.ANativeWindow_getWidth;
    pub const ANativeWindow_getHeight = __root.ANativeWindow_getHeight;
    pub const ANativeWindow_getFormat = __root.ANativeWindow_getFormat;
    pub const ANativeWindow_setBuffersGeometry = __root.ANativeWindow_setBuffersGeometry;
    pub const ANativeWindow_lock = __root.ANativeWindow_lock;
    pub const ANativeWindow_unlockAndPost = __root.ANativeWindow_unlockAndPost;
    pub const ANativeWindow_setBuffersTransform = __root.ANativeWindow_setBuffersTransform;
    pub const ANativeWindow_setBuffersDataSpace = __root.ANativeWindow_setBuffersDataSpace;
    pub const ANativeWindow_getBuffersDataSpace = __root.ANativeWindow_getBuffersDataSpace;
    pub const ANativeWindow_getBuffersDefaultDataSpace = __root.ANativeWindow_getBuffersDefaultDataSpace;
    pub const ANativeWindow_setFrameRate = __root.ANativeWindow_setFrameRate;
    pub const ANativeWindow_tryAllocateBuffers = __root.ANativeWindow_tryAllocateBuffers;
    pub const ANativeWindow_setFrameRateWithChangeStrategy = __root.ANativeWindow_setFrameRateWithChangeStrategy;
    pub const ANativeWindow_clearFrameRate = __root.ANativeWindow_clearFrameRate;
    pub const acquire = __root.ANativeWindow_acquire;
    pub const release = __root.ANativeWindow_release;
    pub const getWidth = __root.ANativeWindow_getWidth;
    pub const getHeight = __root.ANativeWindow_getHeight;
    pub const getFormat = __root.ANativeWindow_getFormat;
    pub const setBuffersGeometry = __root.ANativeWindow_setBuffersGeometry;
    pub const lock = __root.ANativeWindow_lock;
    pub const unlockAndPost = __root.ANativeWindow_unlockAndPost;
    pub const setBuffersTransform = __root.ANativeWindow_setBuffersTransform;
    pub const setBuffersDataSpace = __root.ANativeWindow_setBuffersDataSpace;
    pub const getBuffersDataSpace = __root.ANativeWindow_getBuffersDataSpace;
    pub const getBuffersDefaultDataSpace = __root.ANativeWindow_getBuffersDefaultDataSpace;
    pub const setFrameRate = __root.ANativeWindow_setFrameRate;
    pub const tryAllocateBuffers = __root.ANativeWindow_tryAllocateBuffers;
    pub const setFrameRateWithChangeStrategy = __root.ANativeWindow_setFrameRateWithChangeStrategy;
    pub const clearFrameRate = __root.ANativeWindow_clearFrameRate;
};
pub const ANativeWindow = struct_ANativeWindow;
pub const struct_ANativeWindow_Buffer = extern struct {
    width: i32 = 0,
    height: i32 = 0,
    stride: i32 = 0,
    format: i32 = 0,
    bits: ?*anyopaque = null,
    reserved: [6]u32 = @import("std").mem.zeroes([6]u32),
};
pub const ANativeWindow_Buffer = struct_ANativeWindow_Buffer;
pub extern fn ANativeWindow_acquire(window: ?*ANativeWindow) void;
pub extern fn ANativeWindow_release(window: ?*ANativeWindow) void;
pub extern fn ANativeWindow_getWidth(window: ?*ANativeWindow) i32;
pub extern fn ANativeWindow_getHeight(window: ?*ANativeWindow) i32;
pub extern fn ANativeWindow_getFormat(window: ?*ANativeWindow) i32;
pub extern fn ANativeWindow_setBuffersGeometry(window: ?*ANativeWindow, width: i32, height: i32, format: i32) i32;
pub extern fn ANativeWindow_lock(window: ?*ANativeWindow, outBuffer: [*c]ANativeWindow_Buffer, inOutDirtyBounds: [*c]ARect) i32;
pub extern fn ANativeWindow_unlockAndPost(window: ?*ANativeWindow) i32;
pub extern fn ANativeWindow_setBuffersTransform(window: ?*ANativeWindow, transform: i32) i32;
pub extern fn ANativeWindow_setBuffersDataSpace(window: ?*ANativeWindow, dataSpace: i32) i32;
pub extern fn ANativeWindow_getBuffersDataSpace(window: ?*ANativeWindow) i32;
pub extern fn ANativeWindow_getBuffersDefaultDataSpace(window: ?*ANativeWindow) i32;
pub const ANATIVEWINDOW_FRAME_RATE_COMPATIBILITY_DEFAULT: c_int = 0;
pub const ANATIVEWINDOW_FRAME_RATE_COMPATIBILITY_FIXED_SOURCE: c_int = 1;
pub const enum_ANativeWindow_FrameRateCompatibility = c_uint;
pub extern fn ANativeWindow_setFrameRate(window: ?*ANativeWindow, frameRate: f32, compatibility: i8) i32;
pub extern fn ANativeWindow_tryAllocateBuffers(window: ?*ANativeWindow) void;
pub const ANATIVEWINDOW_CHANGE_FRAME_RATE_ONLY_IF_SEAMLESS: c_int = 0;
pub const ANATIVEWINDOW_CHANGE_FRAME_RATE_ALWAYS: c_int = 1;
pub const enum_ANativeWindow_ChangeFrameRateStrategy = c_uint;
pub extern fn ANativeWindow_setFrameRateWithChangeStrategy(window: ?*ANativeWindow, frameRate: f32, compatibility: i8, changeFrameRateStrategy: i8) i32;
pub fn ANativeWindow_clearFrameRate(arg_window: ?*ANativeWindow) callconv(.c) i32 {
    var window = arg_window;
    _ = &window;
    return ANativeWindow_setFrameRateWithChangeStrategy(window, @floatFromInt(@as(c_int, 0)), ANATIVEWINDOW_FRAME_RATE_COMPATIBILITY_DEFAULT, ANATIVEWINDOW_CHANGE_FRAME_RATE_ONLY_IF_SEAMLESS);
}
pub const struct_ANativeActivity = extern struct {
    callbacks: [*c]struct_ANativeActivityCallbacks = null,
    vm: [*c]JavaVM = null,
    env: [*c]JNIEnv = null,
    clazz: jobject = null,
    internalDataPath: [*c]const u8 = null,
    externalDataPath: [*c]const u8 = null,
    sdkVersion: i32 = 0,
    instance: ?*anyopaque = null,
    assetManager: ?*AAssetManager = null,
    obbPath: [*c]const u8 = null,
    pub const ANativeActivity_onCreate = __root.ANativeActivity_onCreate;
    pub const ANativeActivity_finish = __root.ANativeActivity_finish;
    pub const ANativeActivity_setWindowFormat = __root.ANativeActivity_setWindowFormat;
    pub const ANativeActivity_setWindowFlags = __root.ANativeActivity_setWindowFlags;
    pub const ANativeActivity_showSoftInput = __root.ANativeActivity_showSoftInput;
    pub const ANativeActivity_hideSoftInput = __root.ANativeActivity_hideSoftInput;
    pub const onCreate = __root.ANativeActivity_onCreate;
    pub const finish = __root.ANativeActivity_finish;
    pub const setWindowFormat = __root.ANativeActivity_setWindowFormat;
    pub const setWindowFlags = __root.ANativeActivity_setWindowFlags;
    pub const showSoftInput = __root.ANativeActivity_showSoftInput;
    pub const hideSoftInput = __root.ANativeActivity_hideSoftInput;
};
pub const ANativeActivity = struct_ANativeActivity;
pub const struct_ANativeActivityCallbacks = extern struct {
    onStart: ?*const fn (activity: [*c]ANativeActivity) callconv(.c) void = null,
    onResume: ?*const fn (activity: [*c]ANativeActivity) callconv(.c) void = null,
    onSaveInstanceState: ?*const fn (activity: [*c]ANativeActivity, outSize: [*c]usize) callconv(.c) ?*anyopaque = null,
    onPause: ?*const fn (activity: [*c]ANativeActivity) callconv(.c) void = null,
    onStop: ?*const fn (activity: [*c]ANativeActivity) callconv(.c) void = null,
    onDestroy: ?*const fn (activity: [*c]ANativeActivity) callconv(.c) void = null,
    onWindowFocusChanged: ?*const fn (activity: [*c]ANativeActivity, hasFocus: c_int) callconv(.c) void = null,
    onNativeWindowCreated: ?*const fn (activity: [*c]ANativeActivity, window: ?*ANativeWindow) callconv(.c) void = null,
    onNativeWindowResized: ?*const fn (activity: [*c]ANativeActivity, window: ?*ANativeWindow) callconv(.c) void = null,
    onNativeWindowRedrawNeeded: ?*const fn (activity: [*c]ANativeActivity, window: ?*ANativeWindow) callconv(.c) void = null,
    onNativeWindowDestroyed: ?*const fn (activity: [*c]ANativeActivity, window: ?*ANativeWindow) callconv(.c) void = null,
    onInputQueueCreated: ?*const fn (activity: [*c]ANativeActivity, queue: ?*AInputQueue) callconv(.c) void = null,
    onInputQueueDestroyed: ?*const fn (activity: [*c]ANativeActivity, queue: ?*AInputQueue) callconv(.c) void = null,
    onContentRectChanged: ?*const fn (activity: [*c]ANativeActivity, rect: [*c]const ARect) callconv(.c) void = null,
    onConfigurationChanged: ?*const fn (activity: [*c]ANativeActivity) callconv(.c) void = null,
    onLowMemory: ?*const fn (activity: [*c]ANativeActivity) callconv(.c) void = null,
};
pub const ANativeActivityCallbacks = struct_ANativeActivityCallbacks;
pub const ANativeActivity_createFunc = fn (activity: [*c]ANativeActivity, savedState: ?*anyopaque, savedStateSize: usize) callconv(.c) void;
pub extern fn ANativeActivity_onCreate(activity: [*c]ANativeActivity, savedState: ?*anyopaque, savedStateSize: usize) void;
pub extern fn ANativeActivity_finish(activity: [*c]ANativeActivity) void;
pub extern fn ANativeActivity_setWindowFormat(activity: [*c]ANativeActivity, format: i32) void;
pub extern fn ANativeActivity_setWindowFlags(activity: [*c]ANativeActivity, addFlags: u32, removeFlags: u32) void;
pub const ANATIVEACTIVITY_SHOW_SOFT_INPUT_IMPLICIT: c_int = 1;
pub const ANATIVEACTIVITY_SHOW_SOFT_INPUT_FORCED: c_int = 2;
const enum_unnamed_22 = c_uint;
pub extern fn ANativeActivity_showSoftInput(activity: [*c]ANativeActivity, flags: u32) void;
pub const ANATIVEACTIVITY_HIDE_SOFT_INPUT_IMPLICIT_ONLY: c_int = 1;
pub const ANATIVEACTIVITY_HIDE_SOFT_INPUT_NOT_ALWAYS: c_int = 2;
const enum_unnamed_23 = c_uint;
pub extern fn ANativeActivity_hideSoftInput(activity: [*c]ANativeActivity, flags: u32) void;

pub const __VERSION__ = "Aro aro-zig";
pub const __Aro__ = "";
pub const __STDC__ = @as(c_int, 1);
pub const __STDC_HOSTED__ = @as(c_int, 1);
pub const __STDC_UTF_16__ = @as(c_int, 1);
pub const __STDC_UTF_32__ = @as(c_int, 1);
pub const __STDC_EMBED_NOT_FOUND__ = @as(c_int, 0);
pub const __STDC_EMBED_FOUND__ = @as(c_int, 1);
pub const __STDC_EMBED_EMPTY__ = @as(c_int, 2);
pub const __STDC_VERSION__ = @as(c_long, 201710);
pub const __GNUC__ = @as(c_int, 4);
pub const __GNUC_MINOR__ = @as(c_int, 2);
pub const __GNUC_PATCHLEVEL__ = @as(c_int, 1);
pub const __ARO_EMULATE_NO__ = @as(c_int, 0);
pub const __ARO_EMULATE_CLANG__ = @as(c_int, 1);
pub const __ARO_EMULATE_GCC__ = @as(c_int, 2);
pub const __ARO_EMULATE_MSVC__ = @as(c_int, 3);
pub const __ARO_EMULATE__ = __ARO_EMULATE_CLANG__;
pub inline fn __building_module(x: anytype) @TypeOf(@as(c_int, 0)) {
    _ = &x;
    return @as(c_int, 0);
}
pub const TARGET_OS_WIN32 = @as(c_int, 0);
pub const TARGET_OS_WINDOWS = @as(c_int, 0);
pub const TARGET_OS_LINUX = @as(c_int, 1);
pub const TARGET_OS_UNIX = @as(c_int, 0);
pub const TARGET_OS_MAC = @as(c_int, 0);
pub const TARGET_OS_OSX = @as(c_int, 0);
pub const TARGET_OS_IPHONE = @as(c_int, 0);
pub const TARGET_OS_IOS = @as(c_int, 0);
pub const TARGET_OS_TV = @as(c_int, 0);
pub const TARGET_OS_WATCH = @as(c_int, 0);
pub const TARGET_OS_VISION = @as(c_int, 0);
pub const TARGET_OS_DRIVERKIT = @as(c_int, 0);
pub const TARGET_OS_MACCATALYST = @as(c_int, 0);
pub const TARGET_OS_SIMULATOR = @as(c_int, 0);
pub const TARGET_OS_EMBEDDED = @as(c_int, 0);
pub const TARGET_OS_NANO = @as(c_int, 0);
pub const TARGET_IPHONE_SIMULATOR = @as(c_int, 0);
pub const TARGET_OS_UIKITFORMAC = @as(c_int, 0);
pub const TARGET_OS_UEFI = @as(c_int, 0);
pub const linux = @as(c_int, 1);
pub const __linux = @as(c_int, 1);
pub const __linux__ = @as(c_int, 1);
pub const unix = @as(c_int, 1);
pub const __unix = @as(c_int, 1);
pub const __unix__ = @as(c_int, 1);
pub const __ANDROID__ = @as(c_int, 1);
pub const __aarch64__ = @as(c_int, 1);
pub const __ARM_64BIT_STATE = @as(c_int, 1);
pub const __ARM_ARCH_ISA_A64 = @as(c_int, 1);
pub const __ARM_FEATURE_CLZ = @as(c_int, 1);
pub const __ARM_FEATURE_FMA = @as(c_int, 1);
pub const __ARM_FEATURE_LDREX = @as(c_int, 0xf);
pub const __ARM_FEATURE_IDIV = @as(c_int, 1);
pub const __ARM_FEATURE_DIV = @as(c_int, 1);
pub const __ARM_STATE_ZA = @as(c_int, 1);
pub const __ARM_STATE_ZT0 = @as(c_int, 1);
pub const __ARM_ALIGN_MAX_STACK_PWR = @as(c_int, 4);
pub const __ARM_FEATURE_NUMERIC_MAXMIN = @as(c_int, 1);
pub const __ARM_FEATURE_DIRECTED_ROUNDING = @as(c_int, 1);
pub inline fn __ARM_ACLE_VERSION(year: anytype, quarter: anytype, patch: anytype) @TypeOf(((@as(c_int, 100) * year) + (@as(c_int, 10) * quarter)) + patch) {
    _ = &year;
    _ = &quarter;
    _ = &patch;
    return ((@as(c_int, 100) * year) + (@as(c_int, 10) * quarter)) + patch;
}
pub const __ARM_ACLE = __helpers.promoteIntLiteral(c_int, 202420, .decimal);
pub const __ARM_ARCH = @as(c_int, 8);
pub const __ARM_ARCH_PROFILE = 'A';
pub const __AARCH64EL__ = @as(c_int, 1);
pub const __AARCH64_CMODEL_SMALL__ = @as(c_int, 1);
pub const __ARM_FP = @as(c_int, 0xE);
pub const __ARM_NEON = @as(c_int, 1);
pub const __ARM_NEON_FP = @as(c_int, 0xE);
pub const __ARM_FEATURE_UNALIGNED = @as(c_int, 1);
pub const __ARM_SIZEOF_MINIMAL_ENUM = @as(c_int, 4);
pub const __ARM_SIZEOF_WCHAR_T = @as(c_int, 4);
pub const _LP64 = @as(c_int, 1);
pub const __LP64__ = @as(c_int, 1);
pub const __FLOAT128__ = @as(c_int, 1);
pub const __ORDER_LITTLE_ENDIAN__ = @as(c_int, 1234);
pub const __ORDER_BIG_ENDIAN__ = @as(c_int, 4321);
pub const __ORDER_PDP_ENDIAN__ = @as(c_int, 3412);
pub const __BYTE_ORDER__ = __ORDER_LITTLE_ENDIAN__;
pub const __LITTLE_ENDIAN__ = @as(c_int, 1);
pub const __ELF__ = @as(c_int, 1);
pub const __ATOMIC_RELAXED = @as(c_int, 0);
pub const __ATOMIC_CONSUME = @as(c_int, 1);
pub const __ATOMIC_ACQUIRE = @as(c_int, 2);
pub const __ATOMIC_RELEASE = @as(c_int, 3);
pub const __ATOMIC_ACQ_REL = @as(c_int, 4);
pub const __ATOMIC_SEQ_CST = @as(c_int, 5);
pub const __ATOMIC_BOOL_LOCK_FREE = @as(c_int, 1);
pub const __ATOMIC_CHAR_LOCK_FREE = @as(c_int, 1);
pub const __ATOMIC_CHAR16_T_LOCK_FREE = @as(c_int, 1);
pub const __ATOMIC_CHAR32_T_LOCK_FREE = @as(c_int, 1);
pub const __ATOMIC_WCHAR_T_LOCK_FREE = @as(c_int, 1);
pub const __ATOMIC_WINT_T_LOCK_FREE = @as(c_int, 1);
pub const __ATOMIC_SHORT_LOCK_FREE = @as(c_int, 1);
pub const __ATOMIC_INT_LOCK_FREE = @as(c_int, 1);
pub const __ATOMIC_LONG_LOCK_FREE = @as(c_int, 1);
pub const __ATOMIC_LLONG_LOCK_FREE = @as(c_int, 1);
pub const __ATOMIC_POINTER_LOCK_FREE = @as(c_int, 1);
pub const __CHAR_UNSIGNED__ = @as(c_int, 1);
pub const __WCHAR_UNSIGNED__ = @as(c_int, 1);
pub const __WINT_UNSIGNED__ = @as(c_int, 1);
pub const __CHAR_BIT__ = @as(c_int, 8);
pub const __BOOL_WIDTH__ = @as(c_int, 8);
pub const __SCHAR_MAX__ = @as(c_int, 127);
pub const __SCHAR_WIDTH__ = @as(c_int, 8);
pub const __SHRT_MAX__ = @as(c_int, 32767);
pub const __SHRT_WIDTH__ = @as(c_int, 16);
pub const __INT_MAX__ = __helpers.promoteIntLiteral(c_int, 2147483647, .decimal);
pub const __INT_WIDTH__ = @as(c_int, 32);
pub const __LONG_MAX__ = __helpers.promoteIntLiteral(c_long, 9223372036854775807, .decimal);
pub const __LONG_WIDTH__ = @as(c_int, 64);
pub const __LONG_LONG_MAX__ = @as(c_longlong, 9223372036854775807);
pub const __LONG_LONG_WIDTH__ = @as(c_int, 64);
pub const __WCHAR_MAX__ = __helpers.promoteIntLiteral(c_uint, 4294967295, .decimal);
pub const __WCHAR_WIDTH__ = @as(c_int, 32);
pub const __WINT_MAX__ = __helpers.promoteIntLiteral(c_uint, 4294967295, .decimal);
pub const __WINT_WIDTH__ = @as(c_int, 32);
pub const __INTMAX_MAX__ = __helpers.promoteIntLiteral(c_long, 9223372036854775807, .decimal);
pub const __INTMAX_WIDTH__ = @as(c_int, 64);
pub const __SIZE_MAX__ = __helpers.promoteIntLiteral(c_ulong, 18446744073709551615, .decimal);
pub const __SIZE_WIDTH__ = @as(c_int, 64);
pub const __UINTMAX_MAX__ = __helpers.promoteIntLiteral(c_ulong, 18446744073709551615, .decimal);
pub const __UINTMAX_WIDTH__ = @as(c_int, 64);
pub const __PTRDIFF_MAX__ = __helpers.promoteIntLiteral(c_long, 9223372036854775807, .decimal);
pub const __PTRDIFF_WIDTH__ = @as(c_int, 64);
pub const __INTPTR_MAX__ = __helpers.promoteIntLiteral(c_long, 9223372036854775807, .decimal);
pub const __INTPTR_WIDTH__ = @as(c_int, 64);
pub const __UINTPTR_MAX__ = __helpers.promoteIntLiteral(c_ulong, 18446744073709551615, .decimal);
pub const __UINTPTR_WIDTH__ = @as(c_int, 64);
pub const __SIG_ATOMIC_MAX__ = __helpers.promoteIntLiteral(c_int, 2147483647, .decimal);
pub const __SIG_ATOMIC_WIDTH__ = @as(c_int, 32);
pub const __BITINT_MAXWIDTH__ = __helpers.promoteIntLiteral(c_int, 65535, .decimal);
pub const __SIZEOF_FLOAT__ = @as(c_int, 4);
pub const __SIZEOF_DOUBLE__ = @as(c_int, 8);
pub const __SIZEOF_LONG_DOUBLE__ = @as(c_int, 16);
pub const __SIZEOF_SHORT__ = @as(c_int, 2);
pub const __SIZEOF_INT__ = @as(c_int, 4);
pub const __SIZEOF_LONG__ = @as(c_int, 8);
pub const __SIZEOF_LONG_LONG__ = @as(c_int, 8);
pub const __SIZEOF_POINTER__ = @as(c_int, 8);
pub const __SIZEOF_PTRDIFF_T__ = @as(c_int, 8);
pub const __SIZEOF_SIZE_T__ = @as(c_int, 8);
pub const __SIZEOF_WCHAR_T__ = @as(c_int, 4);
pub const __SIZEOF_WINT_T__ = @as(c_int, 4);
pub const __SIZEOF_INT128__ = @as(c_int, 16);
pub const __INTPTR_TYPE__ = c_long;
pub const __UINTPTR_TYPE__ = c_ulong;
pub const __INTMAX_TYPE__ = c_long;
pub const __INTMAX_C_SUFFIX__ = @compileError("unable to translate macro: undefined identifier `L`");
// <builtin>:147:9
pub const __INTMAX_C = __helpers.L_SUFFIX;
pub const __UINTMAX_TYPE__ = c_ulong;
pub const __UINTMAX_C_SUFFIX__ = @compileError("unable to translate macro: undefined identifier `UL`");
// <builtin>:150:9
pub const __UINTMAX_C = __helpers.UL_SUFFIX;
pub const __PTRDIFF_TYPE__ = c_long;
pub const __SIZE_TYPE__ = c_ulong;
pub const __WCHAR_TYPE__ = c_uint;
pub const __WINT_TYPE__ = c_uint;
pub const __CHAR16_TYPE__ = c_ushort;
pub const __CHAR32_TYPE__ = c_uint;
pub const __INT8_TYPE__ = i8;
pub const __INT8_FMTd__ = "hhd";
pub const __INT8_FMTi__ = "hhi";
pub const __INT8_C_SUFFIX__ = "";
pub inline fn __INT8_C(c: anytype) @TypeOf(c) {
    _ = &c;
    return c;
}
pub const __INT16_TYPE__ = c_short;
pub const __INT16_FMTd__ = "hd";
pub const __INT16_FMTi__ = "hi";
pub const __INT16_C_SUFFIX__ = "";
pub inline fn __INT16_C(c: anytype) @TypeOf(c) {
    _ = &c;
    return c;
}
pub const __INT32_TYPE__ = c_int;
pub const __INT32_FMTd__ = "d";
pub const __INT32_FMTi__ = "i";
pub const __INT32_C_SUFFIX__ = "";
pub inline fn __INT32_C(c: anytype) @TypeOf(c) {
    _ = &c;
    return c;
}
pub const __INT64_TYPE__ = c_long;
pub const __INT64_FMTd__ = "ld";
pub const __INT64_FMTi__ = "li";
pub const __INT64_C_SUFFIX__ = @compileError("unable to translate macro: undefined identifier `L`");
// <builtin>:176:9
pub const __INT64_C = __helpers.L_SUFFIX;
pub const __UINT8_TYPE__ = u8;
pub const __UINT8_FMTo__ = "hho";
pub const __UINT8_FMTu__ = "hhu";
pub const __UINT8_FMTx__ = "hhx";
pub const __UINT8_FMTX__ = "hhX";
pub const __UINT8_C_SUFFIX__ = "";
pub inline fn __UINT8_C(c: anytype) @TypeOf(c) {
    _ = &c;
    return c;
}
pub const __UINT8_MAX__ = @as(c_int, 255);
pub const __INT8_MAX__ = @as(c_int, 127);
pub const __UINT16_TYPE__ = c_ushort;
pub const __UINT16_FMTo__ = "ho";
pub const __UINT16_FMTu__ = "hu";
pub const __UINT16_FMTx__ = "hx";
pub const __UINT16_FMTX__ = "hX";
pub const __UINT16_C_SUFFIX__ = "";
pub inline fn __UINT16_C(c: anytype) @TypeOf(c) {
    _ = &c;
    return c;
}
pub const __UINT16_MAX__ = __helpers.promoteIntLiteral(c_int, 65535, .decimal);
pub const __INT16_MAX__ = @as(c_int, 32767);
pub const __UINT32_TYPE__ = c_uint;
pub const __UINT32_FMTo__ = "o";
pub const __UINT32_FMTu__ = "u";
pub const __UINT32_FMTx__ = "x";
pub const __UINT32_FMTX__ = "X";
pub const __UINT32_C_SUFFIX__ = @compileError("unable to translate macro: undefined identifier `U`");
// <builtin>:201:9
pub const __UINT32_C = __helpers.U_SUFFIX;
pub const __UINT32_MAX__ = __helpers.promoteIntLiteral(c_uint, 4294967295, .decimal);
pub const __INT32_MAX__ = __helpers.promoteIntLiteral(c_int, 2147483647, .decimal);
pub const __UINT64_TYPE__ = c_ulong;
pub const __UINT64_FMTo__ = "lo";
pub const __UINT64_FMTu__ = "lu";
pub const __UINT64_FMTx__ = "lx";
pub const __UINT64_FMTX__ = "lX";
pub const __UINT64_C_SUFFIX__ = @compileError("unable to translate macro: undefined identifier `UL`");
// <builtin>:210:9
pub const __UINT64_C = __helpers.UL_SUFFIX;
pub const __UINT64_MAX__ = __helpers.promoteIntLiteral(c_ulong, 18446744073709551615, .decimal);
pub const __INT64_MAX__ = __helpers.promoteIntLiteral(c_long, 9223372036854775807, .decimal);
pub const __INT_LEAST8_TYPE__ = i8;
pub const __INT_LEAST8_MAX__ = @as(c_int, 127);
pub const __INT_LEAST8_WIDTH__ = @as(c_int, 8);
pub const INT_LEAST8_FMTd__ = "hhd";
pub const INT_LEAST8_FMTi__ = "hhi";
pub const __UINT_LEAST8_TYPE__ = u8;
pub const __UINT_LEAST8_MAX__ = @as(c_int, 255);
pub const UINT_LEAST8_FMTo__ = "hho";
pub const UINT_LEAST8_FMTu__ = "hhu";
pub const UINT_LEAST8_FMTx__ = "hhx";
pub const UINT_LEAST8_FMTX__ = "hhX";
pub const __INT_FAST8_TYPE__ = i8;
pub const __INT_FAST8_MAX__ = @as(c_int, 127);
pub const __INT_FAST8_WIDTH__ = @as(c_int, 8);
pub const INT_FAST8_FMTd__ = "hhd";
pub const INT_FAST8_FMTi__ = "hhi";
pub const __UINT_FAST8_TYPE__ = u8;
pub const __UINT_FAST8_MAX__ = @as(c_int, 255);
pub const UINT_FAST8_FMTo__ = "hho";
pub const UINT_FAST8_FMTu__ = "hhu";
pub const UINT_FAST8_FMTx__ = "hhx";
pub const UINT_FAST8_FMTX__ = "hhX";
pub const __INT_LEAST16_TYPE__ = c_short;
pub const __INT_LEAST16_MAX__ = @as(c_int, 32767);
pub const __INT_LEAST16_WIDTH__ = @as(c_int, 16);
pub const INT_LEAST16_FMTd__ = "hd";
pub const INT_LEAST16_FMTi__ = "hi";
pub const __UINT_LEAST16_TYPE__ = c_ushort;
pub const __UINT_LEAST16_MAX__ = __helpers.promoteIntLiteral(c_int, 65535, .decimal);
pub const UINT_LEAST16_FMTo__ = "ho";
pub const UINT_LEAST16_FMTu__ = "hu";
pub const UINT_LEAST16_FMTx__ = "hx";
pub const UINT_LEAST16_FMTX__ = "hX";
pub const __INT_FAST16_TYPE__ = c_short;
pub const __INT_FAST16_MAX__ = @as(c_int, 32767);
pub const __INT_FAST16_WIDTH__ = @as(c_int, 16);
pub const INT_FAST16_FMTd__ = "hd";
pub const INT_FAST16_FMTi__ = "hi";
pub const __UINT_FAST16_TYPE__ = c_ushort;
pub const __UINT_FAST16_MAX__ = __helpers.promoteIntLiteral(c_int, 65535, .decimal);
pub const UINT_FAST16_FMTo__ = "ho";
pub const UINT_FAST16_FMTu__ = "hu";
pub const UINT_FAST16_FMTx__ = "hx";
pub const UINT_FAST16_FMTX__ = "hX";
pub const __INT_LEAST32_TYPE__ = c_int;
pub const __INT_LEAST32_MAX__ = __helpers.promoteIntLiteral(c_int, 2147483647, .decimal);
pub const __INT_LEAST32_WIDTH__ = @as(c_int, 32);
pub const INT_LEAST32_FMTd__ = "d";
pub const INT_LEAST32_FMTi__ = "i";
pub const __UINT_LEAST32_TYPE__ = c_uint;
pub const __UINT_LEAST32_MAX__ = __helpers.promoteIntLiteral(c_uint, 4294967295, .decimal);
pub const UINT_LEAST32_FMTo__ = "o";
pub const UINT_LEAST32_FMTu__ = "u";
pub const UINT_LEAST32_FMTx__ = "x";
pub const UINT_LEAST32_FMTX__ = "X";
pub const __INT_FAST32_TYPE__ = c_int;
pub const __INT_FAST32_MAX__ = __helpers.promoteIntLiteral(c_int, 2147483647, .decimal);
pub const __INT_FAST32_WIDTH__ = @as(c_int, 32);
pub const INT_FAST32_FMTd__ = "d";
pub const INT_FAST32_FMTi__ = "i";
pub const __UINT_FAST32_TYPE__ = c_uint;
pub const __UINT_FAST32_MAX__ = __helpers.promoteIntLiteral(c_uint, 4294967295, .decimal);
pub const UINT_FAST32_FMTo__ = "o";
pub const UINT_FAST32_FMTu__ = "u";
pub const UINT_FAST32_FMTx__ = "x";
pub const UINT_FAST32_FMTX__ = "X";
pub const __INT_LEAST64_TYPE__ = c_long;
pub const __INT_LEAST64_MAX__ = __helpers.promoteIntLiteral(c_long, 9223372036854775807, .decimal);
pub const __INT_LEAST64_WIDTH__ = @as(c_int, 64);
pub const INT_LEAST64_FMTd__ = "ld";
pub const INT_LEAST64_FMTi__ = "li";
pub const __UINT_LEAST64_TYPE__ = c_ulong;
pub const __UINT_LEAST64_MAX__ = __helpers.promoteIntLiteral(c_ulong, 18446744073709551615, .decimal);
pub const UINT_LEAST64_FMTo__ = "lo";
pub const UINT_LEAST64_FMTu__ = "lu";
pub const UINT_LEAST64_FMTx__ = "lx";
pub const UINT_LEAST64_FMTX__ = "lX";
pub const __INT_FAST64_TYPE__ = c_long;
pub const __INT_FAST64_MAX__ = __helpers.promoteIntLiteral(c_long, 9223372036854775807, .decimal);
pub const __INT_FAST64_WIDTH__ = @as(c_int, 64);
pub const INT_FAST64_FMTd__ = "ld";
pub const INT_FAST64_FMTi__ = "li";
pub const __UINT_FAST64_TYPE__ = c_ulong;
pub const __UINT_FAST64_MAX__ = __helpers.promoteIntLiteral(c_ulong, 18446744073709551615, .decimal);
pub const UINT_FAST64_FMTo__ = "lo";
pub const UINT_FAST64_FMTu__ = "lu";
pub const UINT_FAST64_FMTx__ = "lx";
pub const UINT_FAST64_FMTX__ = "lX";
pub const __FLT16_DENORM_MIN__ = @as(f16, 5.9604644775390625e-8);
pub const __FLT16_HAS_DENORM__ = "";
pub const __FLT16_DIG__ = @as(c_int, 3);
pub const __FLT16_DECIMAL_DIG__ = @as(c_int, 5);
pub const __FLT16_EPSILON__ = @as(f16, 9.765625e-4);
pub const __FLT16_HAS_INFINITY__ = "";
pub const __FLT16_HAS_QUIET_NAN__ = "";
pub const __FLT16_MANT_DIG__ = @as(c_int, 11);
pub const __FLT16_MAX_10_EXP__ = @as(c_int, 4);
pub const __FLT16_MAX_EXP__ = @as(c_int, 16);
pub const __FLT16_MAX__ = @as(f16, 6.5504e+4);
pub const __FLT16_MIN_10_EXP__ = -@as(c_int, 4);
pub const __FLT16_MIN_EXP__ = -@as(c_int, 13);
pub const __FLT16_MIN__ = @as(f16, 6.103515625e-5);
pub const __FLT_DENORM_MIN__ = @as(f32, 1.40129846e-45);
pub const __FLT_HAS_DENORM__ = "";
pub const __FLT_DIG__ = @as(c_int, 6);
pub const __FLT_DECIMAL_DIG__ = @as(c_int, 9);
pub const __FLT_EPSILON__ = @as(f32, 1.19209290e-7);
pub const __FLT_HAS_INFINITY__ = "";
pub const __FLT_HAS_QUIET_NAN__ = "";
pub const __FLT_MANT_DIG__ = @as(c_int, 24);
pub const __FLT_MAX_10_EXP__ = @as(c_int, 38);
pub const __FLT_MAX_EXP__ = @as(c_int, 128);
pub const __FLT_MAX__ = @as(f32, 3.40282347e+38);
pub const __FLT_MIN_10_EXP__ = -@as(c_int, 37);
pub const __FLT_MIN_EXP__ = -@as(c_int, 125);
pub const __FLT_MIN__ = @as(f32, 1.17549435e-38);
pub const __DBL_DENORM_MIN__ = @as(f64, 4.9406564584124654e-324);
pub const __DBL_HAS_DENORM__ = "";
pub const __DBL_DIG__ = @as(c_int, 15);
pub const __DBL_DECIMAL_DIG__ = @as(c_int, 17);
pub const __DBL_EPSILON__ = @as(f64, 2.2204460492503131e-16);
pub const __DBL_HAS_INFINITY__ = "";
pub const __DBL_HAS_QUIET_NAN__ = "";
pub const __DBL_MANT_DIG__ = @as(c_int, 53);
pub const __DBL_MAX_10_EXP__ = @as(c_int, 308);
pub const __DBL_MAX_EXP__ = @as(c_int, 1024);
pub const __DBL_MAX__ = @as(f64, 1.7976931348623157e+308);
pub const __DBL_MIN_10_EXP__ = -@as(c_int, 307);
pub const __DBL_MIN_EXP__ = -@as(c_int, 1021);
pub const __DBL_MIN__ = @as(f64, 2.2250738585072014e-308);
pub const __LDBL_DENORM_MIN__ = @as(c_longdouble, 6.47517511943802511092443895822764655e-4966);
pub const __LDBL_HAS_DENORM__ = "";
pub const __LDBL_DIG__ = @as(c_int, 33);
pub const __LDBL_DECIMAL_DIG__ = @as(c_int, 36);
pub const __LDBL_EPSILON__ = @as(c_longdouble, 1.92592994438723585305597794258492732e-34);
pub const __LDBL_HAS_INFINITY__ = "";
pub const __LDBL_HAS_QUIET_NAN__ = "";
pub const __LDBL_MANT_DIG__ = @as(c_int, 113);
pub const __LDBL_MAX_10_EXP__ = @as(c_int, 4932);
pub const __LDBL_MAX_EXP__ = @as(c_int, 16384);
pub const __LDBL_MAX__ = @as(c_longdouble, 1.18973149535723176508575932662800702e+4932);
pub const __LDBL_MIN_10_EXP__ = -@as(c_int, 4931);
pub const __LDBL_MIN_EXP__ = -@as(c_int, 16381);
pub const __LDBL_MIN__ = @as(c_longdouble, 3.36210314311209350626267781732175260e-4932);
pub const __FLT_EVAL_METHOD__ = @as(c_int, 0);
pub const __FLT_RADIX__ = @as(c_int, 2);
pub const __DECIMAL_DIG__ = __LDBL_DECIMAL_DIG__;
pub const __pic__ = @as(c_int, 2);
pub const __PIC__ = @as(c_int, 2);
pub const __ANDROID_API__ = @as(c_int, 26);
pub const ANDROID_NATIVE_ACTIVITY_H = "";
pub const __CLANG_STDINT_H = "";
pub const _STDINT_H = "";
pub const __BIONIC__ = @as(c_int, 1);
pub const __BEGIN_DECLS = "";
pub const __END_DECLS = "";
pub const __strong_alias = @compileError("unable to translate C expr: unexpected token '__asm__'");
// /home/user/Doubao/chats/38458861828260866/sawdust/android-ndk-r27c/toolchains/llvm/prebuilt/linux-x86_64/sysroot/usr/include/sys/cdefs.h:53:9
pub inline fn __BIONIC_CAST(_k: anytype, _t: anytype, _v: anytype) @TypeOf(_t(_v)) {
    _ = &_k;
    _ = &_t;
    _ = &_v;
    return _t(_v);
}
pub inline fn __BIONIC_ALIGN(__value: anytype, __alignment: anytype) @TypeOf(((__value + __alignment) - @as(c_int, 1)) & ~(__alignment - @as(c_int, 1))) {
    _ = &__value;
    _ = &__alignment;
    return ((__value + __alignment) - @as(c_int, 1)) & ~(__alignment - @as(c_int, 1));
}
pub const __BIONIC_COMPLICATED_NULLNESS = @compileError("unable to translate C expr: unexpected token '_Null_unspecified'");
// /home/user/Doubao/chats/38458861828260866/sawdust/android-ndk-r27c/toolchains/llvm/prebuilt/linux-x86_64/sysroot/usr/include/sys/cdefs.h:71:9
pub inline fn __P(protos: anytype) @TypeOf(protos) {
    _ = &protos;
    return protos;
}
pub const __CONCAT1 = @compileError("unable to translate C expr: unexpected token '##'");
// /home/user/Doubao/chats/38458861828260866/sawdust/android-ndk-r27c/toolchains/llvm/prebuilt/linux-x86_64/sysroot/usr/include/sys/cdefs.h:83:9
pub inline fn __CONCAT(x: anytype, y: anytype) @TypeOf(__CONCAT1(x, y)) {
    _ = &x;
    _ = &y;
    return __CONCAT1(x, y);
}
pub inline fn ___CONCAT(x: anytype, y: anytype) @TypeOf(__CONCAT(x, y)) {
    _ = &x;
    _ = &y;
    return __CONCAT(x, y);
}
pub const __STRING = @compileError("unable to translate C expr: unexpected token ''");
// /home/user/Doubao/chats/38458861828260866/sawdust/android-ndk-r27c/toolchains/llvm/prebuilt/linux-x86_64/sysroot/usr/include/sys/cdefs.h:87:9
pub inline fn ___STRING(x: anytype) @TypeOf(__STRING(x)) {
    _ = &x;
    return __STRING(x);
}
pub const __inline = @compileError("unable to translate C expr: unexpected token '__inline__'");
// /home/user/Doubao/chats/38458861828260866/sawdust/android-ndk-r27c/toolchains/llvm/prebuilt/linux-x86_64/sysroot/usr/include/sys/cdefs.h:95:9
pub const __always_inline = @compileError("unable to translate macro: undefined identifier `__always_inline__`");
// /home/user/Doubao/chats/38458861828260866/sawdust/android-ndk-r27c/toolchains/llvm/prebuilt/linux-x86_64/sysroot/usr/include/sys/cdefs.h:97:9
pub const __attribute_const__ = @compileError("unable to translate C expr: unexpected token '__attribute__'");
// /home/user/Doubao/chats/38458861828260866/sawdust/android-ndk-r27c/toolchains/llvm/prebuilt/linux-x86_64/sysroot/usr/include/sys/cdefs.h:98:9
pub const __attribute_pure__ = @compileError("unable to translate macro: undefined identifier `__pure__`");
// /home/user/Doubao/chats/38458861828260866/sawdust/android-ndk-r27c/toolchains/llvm/prebuilt/linux-x86_64/sysroot/usr/include/sys/cdefs.h:99:9
pub const __dead = @compileError("unable to translate macro: undefined identifier `__noreturn__`");
// /home/user/Doubao/chats/38458861828260866/sawdust/android-ndk-r27c/toolchains/llvm/prebuilt/linux-x86_64/sysroot/usr/include/sys/cdefs.h:100:9
pub const __noreturn = @compileError("unable to translate macro: undefined identifier `__noreturn__`");
// /home/user/Doubao/chats/38458861828260866/sawdust/android-ndk-r27c/toolchains/llvm/prebuilt/linux-x86_64/sysroot/usr/include/sys/cdefs.h:101:9
pub const __mallocfunc = @compileError("unable to translate macro: undefined identifier `__malloc__`");
// /home/user/Doubao/chats/38458861828260866/sawdust/android-ndk-r27c/toolchains/llvm/prebuilt/linux-x86_64/sysroot/usr/include/sys/cdefs.h:102:9
pub const __packed = @compileError("unable to translate macro: undefined identifier `__packed__`");
// /home/user/Doubao/chats/38458861828260866/sawdust/android-ndk-r27c/toolchains/llvm/prebuilt/linux-x86_64/sysroot/usr/include/sys/cdefs.h:103:9
pub const __returns_twice = @compileError("unable to translate macro: undefined identifier `__returns_twice__`");
// /home/user/Doubao/chats/38458861828260866/sawdust/android-ndk-r27c/toolchains/llvm/prebuilt/linux-x86_64/sysroot/usr/include/sys/cdefs.h:104:9
pub const __unused = @compileError("unable to translate macro: undefined identifier `__unused__`");
// /home/user/Doubao/chats/38458861828260866/sawdust/android-ndk-r27c/toolchains/llvm/prebuilt/linux-x86_64/sysroot/usr/include/sys/cdefs.h:105:9
pub const __used = @compileError("unable to translate macro: undefined identifier `__used__`");
// /home/user/Doubao/chats/38458861828260866/sawdust/android-ndk-r27c/toolchains/llvm/prebuilt/linux-x86_64/sysroot/usr/include/sys/cdefs.h:106:9
pub const __printflike = @compileError("unable to translate macro: undefined identifier `__format__`");
// /home/user/Doubao/chats/38458861828260866/sawdust/android-ndk-r27c/toolchains/llvm/prebuilt/linux-x86_64/sysroot/usr/include/sys/cdefs.h:108:9
pub const __scanflike = @compileError("unable to translate macro: undefined identifier `__format__`");
// /home/user/Doubao/chats/38458861828260866/sawdust/android-ndk-r27c/toolchains/llvm/prebuilt/linux-x86_64/sysroot/usr/include/sys/cdefs.h:109:9
pub const __strftimelike = @compileError("unable to translate macro: undefined identifier `__format__`");
// /home/user/Doubao/chats/38458861828260866/sawdust/android-ndk-r27c/toolchains/llvm/prebuilt/linux-x86_64/sysroot/usr/include/sys/cdefs.h:110:9
pub inline fn __predict_true(exp: anytype) @TypeOf(__builtin.expect(exp != @as(c_int, 0), @as(c_int, 1))) {
    _ = &exp;
    return __builtin.expect(exp != @as(c_int, 0), @as(c_int, 1));
}
pub inline fn __predict_false(exp: anytype) @TypeOf(__builtin.expect(exp != @as(c_int, 0), @as(c_int, 0))) {
    _ = &exp;
    return __builtin.expect(exp != @as(c_int, 0), @as(c_int, 0));
}
pub const __wur = @compileError("unable to translate macro: undefined identifier `__warn_unused_result__`");
// /home/user/Doubao/chats/38458861828260866/sawdust/android-ndk-r27c/toolchains/llvm/prebuilt/linux-x86_64/sysroot/usr/include/sys/cdefs.h:143:9
pub const __errorattr = @compileError("unable to translate macro: undefined identifier `__unavailable__`");
// /home/user/Doubao/chats/38458861828260866/sawdust/android-ndk-r27c/toolchains/llvm/prebuilt/linux-x86_64/sysroot/usr/include/sys/cdefs.h:145:9
pub const __warnattr = @compileError("unable to translate macro: undefined identifier `__deprecated__`");
// /home/user/Doubao/chats/38458861828260866/sawdust/android-ndk-r27c/toolchains/llvm/prebuilt/linux-x86_64/sysroot/usr/include/sys/cdefs.h:146:9
pub const __warnattr_real = @compileError("unable to translate macro: undefined identifier `__deprecated__`");
// /home/user/Doubao/chats/38458861828260866/sawdust/android-ndk-r27c/toolchains/llvm/prebuilt/linux-x86_64/sysroot/usr/include/sys/cdefs.h:147:9
pub const __enable_if = @compileError("unable to translate macro: undefined identifier `__enable_if__`");
// /home/user/Doubao/chats/38458861828260866/sawdust/android-ndk-r27c/toolchains/llvm/prebuilt/linux-x86_64/sysroot/usr/include/sys/cdefs.h:148:9
pub const __clang_error_if = @compileError("unable to translate macro: undefined identifier `__diagnose_if__`");
// /home/user/Doubao/chats/38458861828260866/sawdust/android-ndk-r27c/toolchains/llvm/prebuilt/linux-x86_64/sysroot/usr/include/sys/cdefs.h:149:9
pub const __clang_warning_if = @compileError("unable to translate macro: undefined identifier `__diagnose_if__`");
// /home/user/Doubao/chats/38458861828260866/sawdust/android-ndk-r27c/toolchains/llvm/prebuilt/linux-x86_64/sysroot/usr/include/sys/cdefs.h:150:9
pub inline fn __warnattr_strict(msg: anytype) void {
    _ = &msg;
    return;
}
pub inline fn __IDSTRING(_prefix: anytype, _s: anytype) void {
    _ = &_prefix;
    _ = &_s;
    return;
}
pub inline fn __COPYRIGHT(_s: anytype) void {
    _ = &_s;
    return;
}
pub inline fn __FBSDID(_s: anytype) void {
    _ = &_s;
    return;
}
pub inline fn __RCSID(_s: anytype) void {
    _ = &_s;
    return;
}
pub inline fn __SCCSID(_s: anytype) void {
    _ = &_s;
    return;
}
pub inline fn __RENAME_IF_FILE_OFFSET64(func: anytype) void {
    _ = &func;
    return;
}
pub const __WORDSIZE = @as(c_int, 64);
pub const __BIONIC_FORTIFY_UNKNOWN_SIZE = __helpers.cast(usize, -@as(c_int, 1));
pub const __bos_level = @as(c_int, 0);
pub inline fn __bosn(s: anytype, n: anytype) @TypeOf(__builtin.object_size(s, n)) {
    _ = &s;
    _ = &n;
    return __builtin.object_size(s, n);
}
pub inline fn __bos(s: anytype) @TypeOf(__bosn(s, __bos_level)) {
    _ = &s;
    return __bosn(s, __bos_level);
}
pub inline fn __pass_object_size_n(n: anytype) void {
    _ = &n;
    return;
}
pub const __pass_object_size = __pass_object_size_n(__bos_level);
pub const __pass_object_size0 = __pass_object_size_n(@as(c_int, 0));
pub inline fn __bos_unevaluated_lt(bos_val: anytype, val: anytype) @TypeOf((bos_val != __BIONIC_FORTIFY_UNKNOWN_SIZE) and (bos_val < val)) {
    _ = &bos_val;
    _ = &val;
    return (bos_val != __BIONIC_FORTIFY_UNKNOWN_SIZE) and (bos_val < val);
}
pub inline fn __bos_unevaluated_le(bos_val: anytype, val: anytype) @TypeOf((bos_val != __BIONIC_FORTIFY_UNKNOWN_SIZE) and (bos_val <= val)) {
    _ = &bos_val;
    _ = &val;
    return (bos_val != __BIONIC_FORTIFY_UNKNOWN_SIZE) and (bos_val <= val);
}
pub inline fn __bos_dynamic_check_impl_and(bos_val: anytype, op: anytype, index: anytype, cond: anytype) @TypeOf((bos_val == __BIONIC_FORTIFY_UNKNOWN_SIZE) or (((__builtin.constant_p(index) != 0) and ((bos_val ++ op ++ index) != 0)) and (cond != 0))) {
    _ = &bos_val;
    _ = &op;
    _ = &index;
    _ = &cond;
    return (bos_val == __BIONIC_FORTIFY_UNKNOWN_SIZE) or (((__builtin.constant_p(index) != 0) and ((bos_val ++ op ++ index) != 0)) and (cond != 0));
}
pub inline fn __bos_dynamic_check_impl(bos_val: anytype, op: anytype, index: anytype) @TypeOf(__bos_dynamic_check_impl_and(bos_val, op, index, @as(c_int, 1))) {
    _ = &bos_val;
    _ = &op;
    _ = &index;
    return __bos_dynamic_check_impl_and(bos_val, op, index, @as(c_int, 1));
}
pub const __bos_trivially_ge = @compileError("unable to translate C expr: unexpected token '>='");
// /home/user/Doubao/chats/38458861828260866/sawdust/android-ndk-r27c/toolchains/llvm/prebuilt/linux-x86_64/sysroot/usr/include/sys/cdefs.h:299:9
pub const __bos_trivially_gt = @compileError("unable to translate C expr: unexpected token '>'");
// /home/user/Doubao/chats/38458861828260866/sawdust/android-ndk-r27c/toolchains/llvm/prebuilt/linux-x86_64/sysroot/usr/include/sys/cdefs.h:300:9
pub const __overloadable = @compileError("unable to translate macro: undefined identifier `__overloadable__`");
// /home/user/Doubao/chats/38458861828260866/sawdust/android-ndk-r27c/toolchains/llvm/prebuilt/linux-x86_64/sysroot/usr/include/sys/cdefs.h:306:9
pub const __diagnose_as_builtin = @compileError("unable to translate macro: undefined identifier `__diagnose_as_builtin__`");
// /home/user/Doubao/chats/38458861828260866/sawdust/android-ndk-r27c/toolchains/llvm/prebuilt/linux-x86_64/sysroot/usr/include/sys/cdefs.h:308:9
pub const __LIBC_HIDDEN__ = @compileError("unable to translate macro: undefined identifier `__visibility__`");
// /home/user/Doubao/chats/38458861828260866/sawdust/android-ndk-r27c/toolchains/llvm/prebuilt/linux-x86_64/sysroot/usr/include/sys/cdefs.h:311:9
pub const __LIBC32_LEGACY_PUBLIC__ = @compileError("unable to translate macro: undefined identifier `__visibility__`");
// /home/user/Doubao/chats/38458861828260866/sawdust/android-ndk-r27c/toolchains/llvm/prebuilt/linux-x86_64/sysroot/usr/include/sys/cdefs.h:318:9
pub const __RENAME = @compileError("unable to translate C expr: unexpected token '__asm__'");
// /home/user/Doubao/chats/38458861828260866/sawdust/android-ndk-r27c/toolchains/llvm/prebuilt/linux-x86_64/sysroot/usr/include/sys/cdefs.h:324:9
pub inline fn __unsafe_check_mul_overflow(x: anytype, y: anytype) @TypeOf((__SIZE_TYPE__ - __helpers.div(@as(c_int, 1), x)) < y) {
    _ = &x;
    _ = &y;
    return (__SIZE_TYPE__ - __helpers.div(@as(c_int, 1), x)) < y;
}
pub const __BIONIC_AVAILABILITY = @compileError("unable to translate macro: undefined identifier `__availability__`");
// /home/user/Doubao/chats/38458861828260866/sawdust/android-ndk-r27c/toolchains/llvm/prebuilt/linux-x86_64/sysroot/usr/include/android/versioning.h:53:9
pub inline fn __INTRODUCED_IN_NO_GUARD_FOR_NDK(api_level: anytype) void {
    _ = &api_level;
    return;
}
pub const __INTRODUCED_IN = @compileError("unable to translate macro: undefined identifier `introduced`");
// /home/user/Doubao/chats/38458861828260866/sawdust/android-ndk-r27c/toolchains/llvm/prebuilt/linux-x86_64/sysroot/usr/include/android/versioning.h:57:9
pub const __DEPRECATED_IN = @compileError("unable to translate macro: undefined identifier `deprecated`");
// /home/user/Doubao/chats/38458861828260866/sawdust/android-ndk-r27c/toolchains/llvm/prebuilt/linux-x86_64/sysroot/usr/include/android/versioning.h:58:9
pub const __REMOVED_IN = @compileError("unable to translate macro: undefined identifier `obsoleted`");
// /home/user/Doubao/chats/38458861828260866/sawdust/android-ndk-r27c/toolchains/llvm/prebuilt/linux-x86_64/sysroot/usr/include/android/versioning.h:59:9
pub inline fn __INTRODUCED_IN_32(api_level: anytype) void {
    _ = &api_level;
    return;
}
pub const __INTRODUCED_IN_64 = @compileError("unable to translate macro: undefined identifier `introduced`");
// /home/user/Doubao/chats/38458861828260866/sawdust/android-ndk-r27c/toolchains/llvm/prebuilt/linux-x86_64/sysroot/usr/include/android/versioning.h:72:9
pub const __VERSIONER_NO_GUARD = "";
pub const __VERSIONER_FORTIFY_INLINE = "";
pub const __ANDROID_API_FUTURE__ = @as(c_int, 10000);
pub const __ANDROID_API_G__ = @as(c_int, 9);
pub const __ANDROID_API_I__ = @as(c_int, 14);
pub const __ANDROID_API_J__ = @as(c_int, 16);
pub const __ANDROID_API_J_MR1__ = @as(c_int, 17);
pub const __ANDROID_API_J_MR2__ = @as(c_int, 18);
pub const __ANDROID_API_K__ = @as(c_int, 19);
pub const __ANDROID_API_L__ = @as(c_int, 21);
pub const __ANDROID_API_L_MR1__ = @as(c_int, 22);
pub const __ANDROID_API_M__ = @as(c_int, 23);
pub const __ANDROID_API_N__ = @as(c_int, 24);
pub const __ANDROID_API_N_MR1__ = @as(c_int, 25);
pub const __ANDROID_API_O__ = @as(c_int, 26);
pub const __ANDROID_API_O_MR1__ = @as(c_int, 27);
pub const __ANDROID_API_P__ = @as(c_int, 28);
pub const __ANDROID_API_Q__ = @as(c_int, 29);
pub const __ANDROID_API_R__ = @as(c_int, 30);
pub const __ANDROID_API_S__ = @as(c_int, 31);
pub const __ANDROID_API_T__ = @as(c_int, 33);
pub const __ANDROID_API_U__ = @as(c_int, 34);
pub const __ANDROID_API_V__ = @as(c_int, 35);
pub const __ANDROID_NDK__ = @as(c_int, 1);
pub const __NDK_MAJOR__ = @as(c_int, 27);
pub const __NDK_MINOR__ = @as(c_int, 2);
pub const __NDK_BETA__ = @as(c_int, 0);
pub const __NDK_BUILD__ = __helpers.promoteIntLiteral(c_int, 12479018, .decimal);
pub const __NDK_CANARY__ = @as(c_int, 0);
pub const WCHAR_MAX = __WCHAR_MAX__;
pub const WCHAR_MIN = '\x00';
pub const __STDC_VERSION_STDDEF_H__ = @as(c_long, 202311);
pub const NULL = __helpers.cast(?*anyopaque, @as(c_int, 0));
pub const offsetof = @compileError("unable to translate macro: undefined identifier `__builtin_offsetof`");
// zigpy/ziglang/lib/compiler/aro/include/stddef.h:18:9
pub const __BIT_TYPES_DEFINED__ = "";
pub inline fn INT8_C(c: anytype) @TypeOf(c) {
    _ = &c;
    return c;
}
pub inline fn INT_LEAST8_C(c: anytype) @TypeOf(INT8_C(c)) {
    _ = &c;
    return INT8_C(c);
}
pub inline fn INT_FAST8_C(c: anytype) @TypeOf(INT8_C(c)) {
    _ = &c;
    return INT8_C(c);
}
pub inline fn UINT8_C(c: anytype) @TypeOf(c) {
    _ = &c;
    return c;
}
pub inline fn UINT_LEAST8_C(c: anytype) @TypeOf(UINT8_C(c)) {
    _ = &c;
    return UINT8_C(c);
}
pub inline fn UINT_FAST8_C(c: anytype) @TypeOf(UINT8_C(c)) {
    _ = &c;
    return UINT8_C(c);
}
pub inline fn INT16_C(c: anytype) @TypeOf(c) {
    _ = &c;
    return c;
}
pub inline fn INT_LEAST16_C(c: anytype) @TypeOf(INT16_C(c)) {
    _ = &c;
    return INT16_C(c);
}
pub inline fn INT_FAST16_C(c: anytype) @TypeOf(INT32_C(c)) {
    _ = &c;
    return INT32_C(c);
}
pub inline fn UINT16_C(c: anytype) @TypeOf(c) {
    _ = &c;
    return c;
}
pub inline fn UINT_LEAST16_C(c: anytype) @TypeOf(UINT16_C(c)) {
    _ = &c;
    return UINT16_C(c);
}
pub inline fn UINT_FAST16_C(c: anytype) @TypeOf(UINT32_C(c)) {
    _ = &c;
    return UINT32_C(c);
}
pub inline fn INT32_C(c: anytype) @TypeOf(c) {
    _ = &c;
    return c;
}
pub inline fn INT_LEAST32_C(c: anytype) @TypeOf(INT32_C(c)) {
    _ = &c;
    return INT32_C(c);
}
pub inline fn INT_FAST32_C(c: anytype) @TypeOf(INT32_C(c)) {
    _ = &c;
    return INT32_C(c);
}
pub const UINT32_C = __helpers.U_SUFFIX;
pub inline fn UINT_LEAST32_C(c: anytype) @TypeOf(UINT32_C(c)) {
    _ = &c;
    return UINT32_C(c);
}
pub inline fn UINT_FAST32_C(c: anytype) @TypeOf(UINT32_C(c)) {
    _ = &c;
    return UINT32_C(c);
}
pub inline fn INT_LEAST64_C(c: anytype) @TypeOf(INT64_C(c)) {
    _ = &c;
    return INT64_C(c);
}
pub inline fn INT_FAST64_C(c: anytype) @TypeOf(INT64_C(c)) {
    _ = &c;
    return INT64_C(c);
}
pub inline fn UINT_LEAST64_C(c: anytype) @TypeOf(UINT64_C(c)) {
    _ = &c;
    return UINT64_C(c);
}
pub inline fn UINT_FAST64_C(c: anytype) @TypeOf(UINT64_C(c)) {
    _ = &c;
    return UINT64_C(c);
}
pub inline fn INTMAX_C(c: anytype) @TypeOf(INT64_C(c)) {
    _ = &c;
    return INT64_C(c);
}
pub inline fn UINTMAX_C(c: anytype) @TypeOf(UINT64_C(c)) {
    _ = &c;
    return UINT64_C(c);
}
pub const INT64_C = __helpers.L_SUFFIX;
pub const UINT64_C = __helpers.UL_SUFFIX;
pub inline fn INTPTR_C(c: anytype) @TypeOf(INT64_C(c)) {
    _ = &c;
    return INT64_C(c);
}
pub inline fn UINTPTR_C(c: anytype) @TypeOf(UINT64_C(c)) {
    _ = &c;
    return UINT64_C(c);
}
pub inline fn PTRDIFF_C(c: anytype) @TypeOf(INT64_C(c)) {
    _ = &c;
    return INT64_C(c);
}
pub const INT8_MIN = -@as(c_int, 128);
pub const INT8_MAX = @as(c_int, 127);
pub const INT_LEAST8_MIN = INT8_MIN;
pub const INT_LEAST8_MAX = INT8_MAX;
pub const INT_FAST8_MIN = INT8_MIN;
pub const INT_FAST8_MAX = INT8_MAX;
pub const UINT8_MAX = @as(c_int, 255);
pub const UINT_LEAST8_MAX = UINT8_MAX;
pub const UINT_FAST8_MAX = UINT8_MAX;
pub const INT16_MIN = -__helpers.promoteIntLiteral(c_int, 32768, .decimal);
pub const INT16_MAX = @as(c_int, 32767);
pub const INT_LEAST16_MIN = INT16_MIN;
pub const INT_LEAST16_MAX = INT16_MAX;
pub const INT_FAST16_MIN = INT32_MIN;
pub const INT_FAST16_MAX = INT32_MAX;
pub const UINT16_MAX = __helpers.promoteIntLiteral(c_int, 65535, .decimal);
pub const UINT_LEAST16_MAX = UINT16_MAX;
pub const UINT_FAST16_MAX = UINT32_MAX;
pub const INT32_MIN = -__helpers.promoteIntLiteral(c_int, 2147483647, .decimal) - @as(c_int, 1);
pub const INT32_MAX = __helpers.promoteIntLiteral(c_int, 2147483647, .decimal);
pub const INT_LEAST32_MIN = INT32_MIN;
pub const INT_LEAST32_MAX = INT32_MAX;
pub const INT_FAST32_MIN = INT32_MIN;
pub const INT_FAST32_MAX = INT32_MAX;
pub const UINT32_MAX = __helpers.promoteIntLiteral(c_uint, 4294967295, .decimal);
pub const UINT_LEAST32_MAX = UINT32_MAX;
pub const UINT_FAST32_MAX = UINT32_MAX;
pub const INT64_MIN = INT64_C(-__helpers.promoteIntLiteral(c_int, 9223372036854775807, .decimal)) - @as(c_int, 1);
pub const INT64_MAX = INT64_C(__helpers.promoteIntLiteral(c_int, 9223372036854775807, .decimal));
pub const INT_LEAST64_MIN = INT64_MIN;
pub const INT_LEAST64_MAX = INT64_MAX;
pub const INT_FAST64_MIN = INT64_MIN;
pub const INT_FAST64_MAX = INT64_MAX;
pub const UINT64_MAX = UINT64_C(__helpers.promoteIntLiteral(c_int, 18446744073709551615, .decimal));
pub const UINT_LEAST64_MAX = UINT64_MAX;
pub const UINT_FAST64_MAX = UINT64_MAX;
pub const INTMAX_MIN = INT64_MIN;
pub const INTMAX_MAX = INT64_MAX;
pub const UINTMAX_MAX = UINT64_MAX;
pub const SIG_ATOMIC_MAX = INT32_MAX;
pub const SIG_ATOMIC_MIN = INT32_MIN;
pub const WINT_MAX = UINT32_MAX;
pub const WINT_MIN = @as(c_int, 0);
pub const INTPTR_MIN = INT64_MIN;
pub const INTPTR_MAX = INT64_MAX;
pub const UINTPTR_MAX = UINT64_MAX;
pub const PTRDIFF_MIN = INT64_MIN;
pub const PTRDIFF_MAX = INT64_MAX;
pub const SIZE_MAX = UINT64_MAX;
pub const _SYS_TYPES_H_ = "";
pub const _UAPI_LINUX_TYPES_H = "";
pub const _UAPI_ASM_GENERIC_TYPES_H = "";
pub const _UAPI_ASM_GENERIC_INT_LL64_H = "";
pub const __ASM_BITSPERLONG_H = "";
pub const __BITS_PER_LONG = @as(c_int, 64);
pub const _UAPI__ASM_GENERIC_BITS_PER_LONG = "";
pub const _LINUX_POSIX_TYPES_H = "";
pub const _UAPI_LINUX_STDDEF_H = "";
pub const __force = "";
pub const __user = "";
pub const __struct_group = @compileError("unable to translate macro: untranslatable usage of arg `TAG`");
// /home/user/Doubao/chats/38458861828260866/sawdust/android-ndk-r27c/toolchains/llvm/prebuilt/linux-x86_64/sysroot/usr/include/linux/stddef.h:13:9
pub const __DECLARE_FLEX_ARRAY = @compileError("unable to translate macro: undefined identifier `__empty_`");
// /home/user/Doubao/chats/38458861828260866/sawdust/android-ndk-r27c/toolchains/llvm/prebuilt/linux-x86_64/sysroot/usr/include/linux/stddef.h:17:9
pub inline fn __counted_by(m: anytype) void {
    _ = &m;
    return;
}
pub const __FD_SETSIZE = @as(c_int, 1024);
pub const __ASM_POSIX_TYPES_H = "";
pub const __ASM_GENERIC_POSIX_TYPES_H = "";
pub const __bitwise = "";
pub const __bitwise__ = "";
pub const __aligned_u64 = @compileError("unable to translate macro: undefined identifier `aligned`");
// /home/user/Doubao/chats/38458861828260866/sawdust/android-ndk-r27c/toolchains/llvm/prebuilt/linux-x86_64/sysroot/usr/include/linux/types.h:26:9
pub const __aligned_be64 = @compileError("unable to translate macro: undefined identifier `aligned`");
// /home/user/Doubao/chats/38458861828260866/sawdust/android-ndk-r27c/toolchains/llvm/prebuilt/linux-x86_64/sysroot/usr/include/linux/types.h:27:9
pub const __aligned_le64 = @compileError("unable to translate macro: undefined identifier `aligned`");
// /home/user/Doubao/chats/38458861828260866/sawdust/android-ndk-r27c/toolchains/llvm/prebuilt/linux-x86_64/sysroot/usr/include/linux/types.h:28:9
pub const _SSIZE_T_DEFINED_ = "";
pub const __STDC_VERSION_STDARG_H__ = @as(c_int, 0);
pub const va_start = @compileError("unable to translate macro: undefined identifier `__builtin_va_start`");
// zigpy/ziglang/lib/compiler/aro/include/stdarg.h:12:9
pub const va_end = @compileError("unable to translate macro: undefined identifier `__builtin_va_end`");
// zigpy/ziglang/lib/compiler/aro/include/stdarg.h:14:9
pub const va_arg = @compileError("unable to translate macro: undefined identifier `__builtin_va_arg`");
// zigpy/ziglang/lib/compiler/aro/include/stdarg.h:15:9
pub const __va_copy = @compileError("unable to translate macro: undefined identifier `__builtin_va_copy`");
// zigpy/ziglang/lib/compiler/aro/include/stdarg.h:18:9
pub const va_copy = @compileError("unable to translate macro: undefined identifier `__builtin_va_copy`");
// zigpy/ziglang/lib/compiler/aro/include/stdarg.h:22:9
pub const __GNUC_VA_LIST = @as(c_int, 1);
pub const JNIIMPORT = "";
pub const JNIEXPORT = @compileError("unable to translate macro: undefined identifier `visibility`");
// /home/user/Doubao/chats/38458861828260866/sawdust/android-ndk-r27c/toolchains/llvm/prebuilt/linux-x86_64/sysroot/usr/include/jni.h:1105:9
pub const JNICALL = "";
pub const JNI_FALSE = @as(c_int, 0);
pub const JNI_TRUE = @as(c_int, 1);
pub const JNI_VERSION_1_1 = __helpers.promoteIntLiteral(c_int, 0x00010001, .hex);
pub const JNI_VERSION_1_2 = __helpers.promoteIntLiteral(c_int, 0x00010002, .hex);
pub const JNI_VERSION_1_4 = __helpers.promoteIntLiteral(c_int, 0x00010004, .hex);
pub const JNI_VERSION_1_6 = __helpers.promoteIntLiteral(c_int, 0x00010006, .hex);
pub const JNI_OK = @as(c_int, 0);
pub const JNI_ERR = -@as(c_int, 1);
pub const JNI_EDETACHED = -@as(c_int, 2);
pub const JNI_EVERSION = -@as(c_int, 3);
pub const JNI_ENOMEM = -@as(c_int, 4);
pub const JNI_EEXIST = -@as(c_int, 5);
pub const JNI_EINVAL = -@as(c_int, 6);
pub const JNI_COMMIT = @as(c_int, 1);
pub const JNI_ABORT = @as(c_int, 2);
pub const ANDROID_ASSET_MANAGER_H = "";
pub const _ANDROID_INPUT_H = "";
pub const _ANDROID_KEYCODES_H = "";
pub const ANDROID_LOOPER_H = "";
pub const AMOTION_EVENT_ACTION_POINTER_INDEX_SHIFT = @as(c_int, 8);
pub const ANDROID_NATIVE_WINDOW_H = "";
pub const @"bool" = bool;
pub const @"true" = @as(c_int, 1);
pub const @"false" = @as(c_int, 0);
pub const __bool_true_false_are_defined = @as(c_int, 1);
pub const ANDROID_DATA_SPACE_H = "";
pub const __CLANG_INTTYPES_H = "";
pub const _INTTYPES_H_ = "";
pub const __PRI_64_prefix = "l";
pub const __PRI_PTR_prefix = "l";
pub const __PRI_FAST_prefix = __PRI_PTR_prefix;
pub const PRId8 = "d";
pub const PRId16 = "d";
pub const PRId32 = "d";
pub const PRId64 = __PRI_64_prefix ++ "d";
pub const PRIdLEAST8 = "d";
pub const PRIdLEAST16 = "d";
pub const PRIdLEAST32 = "d";
pub const PRIdLEAST64 = __PRI_64_prefix ++ "d";
pub const PRIdFAST8 = "d";
pub const PRIdFAST16 = __PRI_FAST_prefix ++ "d";
pub const PRIdFAST32 = __PRI_FAST_prefix ++ "d";
pub const PRIdFAST64 = __PRI_64_prefix ++ "d";
pub const PRIdMAX = "jd";
pub const PRIdPTR = __PRI_PTR_prefix ++ "d";
pub const PRIi8 = "i";
pub const PRIi16 = "i";
pub const PRIi32 = "i";
pub const PRIi64 = __PRI_64_prefix ++ "i";
pub const PRIiLEAST8 = "i";
pub const PRIiLEAST16 = "i";
pub const PRIiLEAST32 = "i";
pub const PRIiLEAST64 = __PRI_64_prefix ++ "i";
pub const PRIiFAST8 = "i";
pub const PRIiFAST16 = __PRI_FAST_prefix ++ "i";
pub const PRIiFAST32 = __PRI_FAST_prefix ++ "i";
pub const PRIiFAST64 = __PRI_64_prefix ++ "i";
pub const PRIiMAX = "ji";
pub const PRIiPTR = __PRI_PTR_prefix ++ "i";
pub const PRIb8 = "b";
pub const PRIb16 = "b";
pub const PRIb32 = "b";
pub const PRIb64 = __PRI_64_prefix ++ "b";
pub const PRIbLEAST8 = "b";
pub const PRIbLEAST16 = "b";
pub const PRIbLEAST32 = "b";
pub const PRIbLEAST64 = __PRI_64_prefix ++ "b";
pub const PRIbFAST8 = "b";
pub const PRIbFAST16 = __PRI_FAST_prefix ++ "b";
pub const PRIbFAST32 = __PRI_FAST_prefix ++ "b";
pub const PRIbFAST64 = __PRI_64_prefix ++ "b";
pub const PRIbMAX = "jb";
pub const PRIbPTR = __PRI_PTR_prefix ++ "b";
pub const PRIB8 = "B";
pub const PRIB16 = "B";
pub const PRIB32 = "B";
pub const PRIB64 = __PRI_64_prefix ++ "B";
pub const PRIBLEAST8 = "B";
pub const PRIBLEAST16 = "B";
pub const PRIBLEAST32 = "B";
pub const PRIBLEAST64 = __PRI_64_prefix ++ "B";
pub const PRIBFAST8 = "B";
pub const PRIBFAST16 = __PRI_FAST_prefix ++ "B";
pub const PRIBFAST32 = __PRI_FAST_prefix ++ "B";
pub const PRIBFAST64 = __PRI_64_prefix ++ "B";
pub const PRIBMAX = "jB";
pub const PRIBPTR = __PRI_PTR_prefix ++ "B";
pub const PRIo8 = "o";
pub const PRIo16 = "o";
pub const PRIo32 = "o";
pub const PRIo64 = __PRI_64_prefix ++ "o";
pub const PRIoLEAST8 = "o";
pub const PRIoLEAST16 = "o";
pub const PRIoLEAST32 = "o";
pub const PRIoLEAST64 = __PRI_64_prefix ++ "o";
pub const PRIoFAST8 = "o";
pub const PRIoFAST16 = __PRI_FAST_prefix ++ "o";
pub const PRIoFAST32 = __PRI_FAST_prefix ++ "o";
pub const PRIoFAST64 = __PRI_64_prefix ++ "o";
pub const PRIoMAX = "jo";
pub const PRIoPTR = __PRI_PTR_prefix ++ "o";
pub const PRIu8 = "u";
pub const PRIu16 = "u";
pub const PRIu32 = "u";
pub const PRIu64 = __PRI_64_prefix ++ "u";
pub const PRIuLEAST8 = "u";
pub const PRIuLEAST16 = "u";
pub const PRIuLEAST32 = "u";
pub const PRIuLEAST64 = __PRI_64_prefix ++ "u";
pub const PRIuFAST8 = "u";
pub const PRIuFAST16 = __PRI_FAST_prefix ++ "u";
pub const PRIuFAST32 = __PRI_FAST_prefix ++ "u";
pub const PRIuFAST64 = __PRI_64_prefix ++ "u";
pub const PRIuMAX = "ju";
pub const PRIuPTR = __PRI_PTR_prefix ++ "u";
pub const PRIx8 = "x";
pub const PRIx16 = "x";
pub const PRIx32 = "x";
pub const PRIx64 = __PRI_64_prefix ++ "x";
pub const PRIxLEAST8 = "x";
pub const PRIxLEAST16 = "x";
pub const PRIxLEAST32 = "x";
pub const PRIxLEAST64 = __PRI_64_prefix ++ "x";
pub const PRIxFAST8 = "x";
pub const PRIxFAST16 = __PRI_FAST_prefix ++ "x";
pub const PRIxFAST32 = __PRI_FAST_prefix ++ "x";
pub const PRIxFAST64 = __PRI_64_prefix ++ "x";
pub const PRIxMAX = "jx";
pub const PRIxPTR = __PRI_PTR_prefix ++ "x";
pub const PRIX8 = "X";
pub const PRIX16 = "X";
pub const PRIX32 = "X";
pub const PRIX64 = __PRI_64_prefix ++ "X";
pub const PRIXLEAST8 = "X";
pub const PRIXLEAST16 = "X";
pub const PRIXLEAST32 = "X";
pub const PRIXLEAST64 = __PRI_64_prefix ++ "X";
pub const PRIXFAST8 = "X";
pub const PRIXFAST16 = __PRI_FAST_prefix ++ "X";
pub const PRIXFAST32 = __PRI_FAST_prefix ++ "X";
pub const PRIXFAST64 = __PRI_64_prefix ++ "X";
pub const PRIXMAX = "jX";
pub const PRIXPTR = __PRI_PTR_prefix ++ "X";
pub const SCNd8 = "hhd";
pub const SCNd16 = "hd";
pub const SCNd32 = "d";
pub const SCNd64 = __PRI_64_prefix ++ "d";
pub const SCNdLEAST8 = "hhd";
pub const SCNdLEAST16 = "hd";
pub const SCNdLEAST32 = "d";
pub const SCNdLEAST64 = __PRI_64_prefix ++ "d";
pub const SCNdFAST8 = "hhd";
pub const SCNdFAST16 = __PRI_FAST_prefix ++ "d";
pub const SCNdFAST32 = __PRI_FAST_prefix ++ "d";
pub const SCNdFAST64 = __PRI_64_prefix ++ "d";
pub const SCNdMAX = "jd";
pub const SCNdPTR = __PRI_PTR_prefix ++ "d";
pub const SCNi8 = "hhi";
pub const SCNi16 = "hi";
pub const SCNi32 = "i";
pub const SCNi64 = __PRI_64_prefix ++ "i";
pub const SCNiLEAST8 = "hhi";
pub const SCNiLEAST16 = "hi";
pub const SCNiLEAST32 = "i";
pub const SCNiLEAST64 = __PRI_64_prefix ++ "i";
pub const SCNiFAST8 = "hhi";
pub const SCNiFAST16 = __PRI_FAST_prefix ++ "i";
pub const SCNiFAST32 = __PRI_FAST_prefix ++ "i";
pub const SCNiFAST64 = __PRI_64_prefix ++ "i";
pub const SCNiMAX = "ji";
pub const SCNiPTR = __PRI_PTR_prefix ++ "i";
pub const SCNb8 = "hhb";
pub const SCNb16 = "hb";
pub const SCNb32 = "b";
pub const SCNb64 = __PRI_64_prefix ++ "b";
pub const SCNbLEAST8 = "hhb";
pub const SCNbLEAST16 = "hb";
pub const SCNbLEAST32 = "b";
pub const SCNbLEAST64 = __PRI_64_prefix ++ "b";
pub const SCNbFAST8 = "hhb";
pub const SCNbFAST16 = __PRI_FAST_prefix ++ "b";
pub const SCNbFAST32 = __PRI_FAST_prefix ++ "b";
pub const SCNbFAST64 = __PRI_64_prefix ++ "b";
pub const SCNbMAX = "jb";
pub const SCNbPTR = __PRI_PTR_prefix ++ "b";
pub const SCNB8 = "hhB";
pub const SCNB16 = "hB";
pub const SCNB32 = "B";
pub const SCNB64 = __PRI_64_prefix ++ "B";
pub const SCNBLEAST8 = "hhB";
pub const SCNBLEAST16 = "hB";
pub const SCNBLEAST32 = "B";
pub const SCNBLEAST64 = __PRI_64_prefix ++ "B";
pub const SCNBFAST8 = "hhB";
pub const SCNBFAST16 = __PRI_FAST_prefix ++ "B";
pub const SCNBFAST32 = __PRI_FAST_prefix ++ "B";
pub const SCNBFAST64 = __PRI_64_prefix ++ "B";
pub const SCNBMAX = "jB";
pub const SCNBPTR = __PRI_PTR_prefix ++ "B";
pub const SCNo8 = "hho";
pub const SCNo16 = "ho";
pub const SCNo32 = "o";
pub const SCNo64 = __PRI_64_prefix ++ "o";
pub const SCNoLEAST8 = "hho";
pub const SCNoLEAST16 = "ho";
pub const SCNoLEAST32 = "o";
pub const SCNoLEAST64 = __PRI_64_prefix ++ "o";
pub const SCNoFAST8 = "hho";
pub const SCNoFAST16 = __PRI_FAST_prefix ++ "o";
pub const SCNoFAST32 = __PRI_FAST_prefix ++ "o";
pub const SCNoFAST64 = __PRI_64_prefix ++ "o";
pub const SCNoMAX = "jo";
pub const SCNoPTR = __PRI_PTR_prefix ++ "o";
pub const SCNu8 = "hhu";
pub const SCNu16 = "hu";
pub const SCNu32 = "u";
pub const SCNu64 = __PRI_64_prefix ++ "u";
pub const SCNuLEAST8 = "hhu";
pub const SCNuLEAST16 = "hu";
pub const SCNuLEAST32 = "u";
pub const SCNuLEAST64 = __PRI_64_prefix ++ "u";
pub const SCNuFAST8 = "hhu";
pub const SCNuFAST16 = __PRI_FAST_prefix ++ "u";
pub const SCNuFAST32 = __PRI_FAST_prefix ++ "u";
pub const SCNuFAST64 = __PRI_64_prefix ++ "u";
pub const SCNuMAX = "ju";
pub const SCNuPTR = __PRI_PTR_prefix ++ "u";
pub const SCNx8 = "hhx";
pub const SCNx16 = "hx";
pub const SCNx32 = "x";
pub const SCNx64 = __PRI_64_prefix ++ "x";
pub const SCNxLEAST8 = "hhx";
pub const SCNxLEAST16 = "hx";
pub const SCNxLEAST32 = "x";
pub const SCNxLEAST64 = __PRI_64_prefix ++ "x";
pub const SCNxFAST8 = "hhx";
pub const SCNxFAST16 = __PRI_FAST_prefix ++ "x";
pub const SCNxFAST32 = __PRI_FAST_prefix ++ "x";
pub const SCNxFAST64 = __PRI_64_prefix ++ "x";
pub const SCNxMAX = "jx";
pub const SCNxPTR = __PRI_PTR_prefix ++ "x";
pub const ANDROID_HARDWARE_BUFFER_H = "";
pub const ANDROID_RECT_H = "";
pub const _jfieldID = struct__jfieldID;
pub const _jmethodID = struct__jmethodID;
pub const JNINativeInterface = struct_JNINativeInterface;
pub const JNIInvokeInterface = struct_JNIInvokeInterface;
pub const _JNIEnv = struct__JNIEnv;
pub const _JavaVM = struct__JavaVM;
pub const AMotionClassification = enum_AMotionClassification;
pub const ADataSpace = enum_ADataSpace;
pub const AHardwareBuffer_Format = enum_AHardwareBuffer_Format;
pub const AHardwareBuffer_UsageFlags = enum_AHardwareBuffer_UsageFlags;
pub const ANativeWindow_LegacyFormat = enum_ANativeWindow_LegacyFormat;
pub const ANativeWindowTransform = enum_ANativeWindowTransform;
pub const ANativeWindow_FrameRateCompatibility = enum_ANativeWindow_FrameRateCompatibility;
pub const ANativeWindow_ChangeFrameRateStrategy = enum_ANativeWindow_ChangeFrameRateStrategy;
