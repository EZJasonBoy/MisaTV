// Adapted from zhkl0228/unidbg-android 0.9.9, Apache-2.0 (see LICENSE and NOTICE).
// Modification: translate the emulated cache prefix before handing a string to the VM.
package com.github.unidbg.linux.android.dvm;

public class StringObject extends DvmObject<String> {
    public StringObject(VM vm, String value) {
        super(vm.resolveClass("java/lang/String"), GuestCache.map(value));
        if (value == null) throw new NullPointerException();
    }

    @Override
    public String toString() {
        return value == null ? null : '"' + value + '"';
    }
}
