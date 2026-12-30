use super::Store;
use crate::jni_ffi::{
    JMethodId, JNIEnv, JValue, JavaVM, jint, jobject, make_jbyte_array, make_jstring,
    read_jbyte_array,
};
use std::ptr;
use uuid::Uuid;

const JNI_VERSION_1_6: jint = 0x0001_0006;
const JNI_EDETACHED: jint = -2;
const MAX_RECORD_BYTES: usize = 4096;

pub(in crate::host_bridge) struct JavaStore {
    vm: *mut JavaVM,
    store: jobject,
    transact: JMethodId,
}

// JNI global references and method IDs belong to the VM. Each call obtains a thread-local JNIEnv.
unsafe impl Send for JavaStore {}
unsafe impl Sync for JavaStore {}

impl JavaStore {
    /// `env` and `store` must be live references from the calling Java thread.
    pub(crate) unsafe fn from_object(env: *mut JNIEnv, store: jobject) -> Option<Box<dyn Store>> {
        if env.is_null() || store.is_null() {
            return None;
        }
        unsafe {
            let table = &**env;
            let mut vm = ptr::null_mut();
            if (table.get_java_vm)(env, &mut vm) != 0 || vm.is_null() {
                return None;
            }
            let class = (table.get_object_class)(env, store);
            if clear_exception(env) || class.is_null() {
                return None;
            }
            let transact = (table.get_method_id)(
                env,
                class,
                c"transact".as_ptr(),
                c"(ILjava/lang/String;[B)[B".as_ptr(),
            );
            if clear_exception(env) || transact.is_null() {
                return None;
            }
            let store = (table.new_global_ref)(env, store);
            if clear_exception(env) || store.is_null() {
                return None;
            }
            Some(Box::new(Self {
                vm,
                store,
                transact,
            }))
        }
    }

    fn invoke(&self, op: jint, id: Uuid, data: Option<&[u8]>) -> Option<Vec<u8>> {
        let thread = self.thread()?;
        let env = thread.env;
        unsafe {
            let table = &**env;
            if (table.push_local_frame)(env, 4) != 0 {
                clear_exception(env);
                return None;
            }
            let result = (|| {
                let id = make_jstring(env, &id.to_string());
                if id.is_null() || clear_exception(env) {
                    return None;
                }
                let input = match data {
                    Some(value) => {
                        let input = make_jbyte_array(env, value);
                        if input.is_null() || clear_exception(env) {
                            return None;
                        }
                        input
                    }
                    None => ptr::null_mut(),
                };
                let args = [
                    JValue { int: op },
                    JValue { object: id },
                    JValue { object: input },
                ];
                let output =
                    (table.call_object_method)(env, self.store, self.transact, args.as_ptr());
                if clear_exception(env) {
                    return None;
                }
                read_jbyte_array(env, output, MAX_RECORD_BYTES)
            })();
            clear_exception(env);
            (table.pop_local_frame)(env, ptr::null_mut());
            result
        }
    }

    fn thread(&self) -> Option<JniThread> {
        unsafe {
            let vm = &**self.vm;
            let mut env = ptr::null_mut();
            match (vm.get_env)(self.vm, &mut env, JNI_VERSION_1_6) {
                0 => Some(JniThread {
                    vm: self.vm,
                    env,
                    attached: false,
                }),
                JNI_EDETACHED
                    if (vm.attach_current_thread_as_daemon)(self.vm, &mut env, ptr::null_mut())
                        == 0 =>
                {
                    Some(JniThread {
                        vm: self.vm,
                        env,
                        attached: true,
                    })
                }
                _ => None,
            }
        }
    }
}

unsafe fn clear_exception(env: *mut JNIEnv) -> bool {
    unsafe {
        let table = &**env;
        if (table.exception_check)(env) == 0 {
            return false;
        }
        (table.exception_clear)(env);
        true
    }
}

struct JniThread {
    vm: *mut JavaVM,
    env: *mut JNIEnv,
    attached: bool,
}

impl Drop for JniThread {
    fn drop(&mut self) {
        if self.attached {
            unsafe { ((**self.vm).detach_current_thread)(self.vm) };
        }
    }
}

impl Drop for JavaStore {
    fn drop(&mut self) {
        if let Some(thread) = self.thread() {
            unsafe { ((**thread.env).delete_global_ref)(thread.env, self.store) };
        }
    }
}

impl Store for JavaStore {
    fn load(&self, id: Uuid) -> Option<Vec<u8>> {
        self.invoke(0, id, None)
    }

    fn save(&self, id: Uuid, data: &[u8]) -> bool {
        data.len() <= MAX_RECORD_BYTES && self.invoke(1, id, Some(data)).is_some()
    }

    fn remove(&self, id: Uuid) -> bool {
        self.invoke(2, id, None).is_some()
    }
}
