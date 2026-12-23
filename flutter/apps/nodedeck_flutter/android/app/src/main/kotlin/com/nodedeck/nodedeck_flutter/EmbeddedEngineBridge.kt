package com.nodedeck.nodedeck_flutter

object EmbeddedEngineBridge {
    init {
        System.loadLibrary("nodedeck_mobile_ffi")
    }

    @JvmStatic
    external fun nativeStartEngine(stateDir: String): String

    @JvmStatic
    external fun nativeStopEngine()
}
