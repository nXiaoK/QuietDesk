//! Minimal, zero-dependency JNI 1.6 C ABI definitions matching `<jni.h>` frozen vtable slots.

#![allow(non_camel_case_types)]

use std::ffi::{CStr, CString, c_char, c_void};

pub type jboolean = u8;
pub type jbyte = i8;
pub type jint = i32;
pub type jsize = jint;
pub type jlong = i64;
pub type jobject = *mut c_void;
pub type jclass = jobject;
pub type jstring = jobject;
pub type jbyteArray = jobject;
pub type jfloatArray = jobject;
pub type JNIEnv = *const JNINativeInterface;
pub(crate) type JavaVM = *const JNIInvokeInterface;
pub(crate) type JMethodId = *mut c_void;

#[repr(C)]
pub(crate) union JValue {
    pub(crate) object: jobject,
    pub(crate) int: jint,
    _alignment: i64,
}

#[repr(C)]
pub(crate) struct JNIInvokeInterface {
    reserved: [*const c_void; 5],
    pub(crate) detach_current_thread: unsafe extern "system" fn(*mut JavaVM) -> jint,
    pub(crate) get_env: unsafe extern "system" fn(*mut JavaVM, *mut *mut JNIEnv, jint) -> jint,
    pub(crate) attach_current_thread_as_daemon:
        unsafe extern "system" fn(*mut JavaVM, *mut *mut JNIEnv, *mut c_void) -> jint,
}

#[repr(C)]
pub struct JNINativeInterface {
    reserved: [*const c_void; 17],
    pub(crate) exception_clear: unsafe extern "system" fn(*mut JNIEnv),
    reserved_fatal_error: *const c_void,
    pub(crate) push_local_frame: unsafe extern "system" fn(*mut JNIEnv, jint) -> jint,
    pub(crate) pop_local_frame: unsafe extern "system" fn(*mut JNIEnv, jobject) -> jobject,
    pub(crate) new_global_ref: unsafe extern "system" fn(*mut JNIEnv, jobject) -> jobject,
    pub(crate) delete_global_ref: unsafe extern "system" fn(*mut JNIEnv, jobject),
    reserved_references_and_construction: [*const c_void; 8],
    pub(crate) get_object_class: unsafe extern "system" fn(*mut JNIEnv, jobject) -> jclass,
    reserved_instance_of: *const c_void,
    pub(crate) get_method_id:
        unsafe extern "system" fn(*mut JNIEnv, jclass, *const c_char, *const c_char) -> JMethodId,
    reserved_object_call: [*const c_void; 2],
    pub(crate) call_object_method:
        unsafe extern "system" fn(*mut JNIEnv, jobject, JMethodId, *const JValue) -> jobject,
    reserved_methods_and_fields: [*const c_void; 130],
    pub new_string_utf: unsafe extern "system" fn(*mut JNIEnv, *const c_char) -> jstring, // 167
    pub get_string_utf_len: unsafe extern "system" fn(*mut JNIEnv, jstring) -> jsize,     // 168
    pub get_string_utf_chars:
        unsafe extern "system" fn(*mut JNIEnv, jstring, *mut jboolean) -> *const c_char, // 169
    pub release_string_utf_chars: unsafe extern "system" fn(*mut JNIEnv, jstring, *const c_char), // 170
    pub get_array_length: unsafe extern "system" fn(*mut JNIEnv, jobject) -> jsize, // 171
    reserved_arrays: [*const c_void; 4],                                            // 172..175
    pub new_byte_array: unsafe extern "system" fn(*mut JNIEnv, jsize) -> jbyteArray, // 176
    reserved_prim_new: [*const c_void; 4],                                          // 177..180
    pub new_float_array: unsafe extern "system" fn(*mut JNIEnv, jsize) -> jfloatArray, // 181
    reserved_elems: [*const c_void; 18],                                            // 182..199
    pub get_byte_array_region:
        unsafe extern "system" fn(*mut JNIEnv, jbyteArray, jsize, jsize, *mut jbyte), // 200
    reserved_get_regions: [*const c_void; 7],                                       // 201..207
    pub set_byte_array_region:
        unsafe extern "system" fn(*mut JNIEnv, jbyteArray, jsize, jsize, *const jbyte), // 208
    reserved_set_regions: [*const c_void; 4],                                       // 209..212
    pub set_float_array_region:
        unsafe extern "system" fn(*mut JNIEnv, jfloatArray, jsize, jsize, *const f32), // 213
    reserved_after_arrays: [*const c_void; 5],
    pub(crate) get_java_vm: unsafe extern "system" fn(*mut JNIEnv, *mut *mut JavaVM) -> jint,
    reserved_critical_access: [*const c_void; 8],
    pub(crate) exception_check: unsafe extern "system" fn(*mut JNIEnv) -> jboolean,
}

/// Safely copies a Java `String` into a Rust `String`.
///
/// # Safety
/// `env` must be a valid JNI thread pointer and `input` must be null or a valid `jstring`.
pub unsafe fn read_jstring(env: *mut JNIEnv, input: jstring) -> Option<String> {
    if env.is_null() || input.is_null() {
        return None;
    }
    unsafe {
        let table = &*(*env);
        let chars = (table.get_string_utf_chars)(env, input, std::ptr::null_mut());
        if chars.is_null() {
            return None;
        }
        let owned = CStr::from_ptr(chars).to_string_lossy().into_owned();
        (table.release_string_utf_chars)(env, input, chars);
        Some(owned)
    }
}

/// Allocates a Java `String` from a UTF-8 slice.
///
/// # Safety
/// `env` must be a valid JNI thread pointer.
pub unsafe fn make_jstring(env: *mut JNIEnv, text: &str) -> jstring {
    if env.is_null() {
        return std::ptr::null_mut();
    }
    // Strip any interior NULs so `CString` always succeeds cleanly.
    let sanitized: Vec<u8> = text.bytes().filter(|&b| b != 0).collect();
    let Ok(c_str) = CString::new(sanitized) else {
        return std::ptr::null_mut();
    };
    unsafe {
        let table = &*(*env);
        (table.new_string_utf)(env, c_str.as_ptr())
    }
}

/// Allocates a Java `byte[]` from a byte slice.
///
/// # Safety
/// `env` must be a valid JNI thread pointer.
pub unsafe fn make_jbyte_array(env: *mut JNIEnv, bytes: &[u8]) -> jbyteArray {
    if env.is_null() || bytes.len() > i32::MAX as usize {
        return std::ptr::null_mut();
    }
    unsafe {
        let table = &*(*env);
        let array = (table.new_byte_array)(env, bytes.len() as jsize);
        if !array.is_null() && !bytes.is_empty() {
            (table.set_byte_array_region)(
                env,
                array,
                0,
                bytes.len() as jsize,
                bytes.as_ptr() as *const jbyte,
            );
        }
        array
    }
}

/// Copies a Java `byte[]` up to `max_len` bytes into a Rust `Vec<u8>`.
///
/// # Safety
/// `env` must be a valid JNI thread pointer and `array` must be null or a valid `jbyteArray`.
pub unsafe fn read_jbyte_array(
    env: *mut JNIEnv,
    array: jbyteArray,
    max_len: usize,
) -> Option<Vec<u8>> {
    if env.is_null() || array.is_null() {
        return None;
    }
    unsafe {
        let table = &*(*env);
        let len = (table.get_array_length)(env, array);
        if len < 0 || (len as usize) > max_len {
            return None;
        }
        let mut out = vec![0u8; len as usize];
        if len > 0 {
            (table.get_byte_array_region)(env, array, 0, len, out.as_mut_ptr() as *mut jbyte);
        }
        Some(out)
    }
}

/// Allocates a Java `float[]` from an `f32` slice.
///
/// # Safety
/// `env` must be a valid JNI thread pointer.
pub unsafe fn make_jfloat_array(env: *mut JNIEnv, floats: &[f32]) -> jfloatArray {
    if env.is_null() || floats.len() > i32::MAX as usize {
        return std::ptr::null_mut();
    }
    unsafe {
        let table = &*(*env);
        let array = (table.new_float_array)(env, floats.len() as jsize);
        if !array.is_null() && !floats.is_empty() {
            (table.set_float_array_region)(env, array, 0, floats.len() as jsize, floats.as_ptr());
        }
        array
    }
}
