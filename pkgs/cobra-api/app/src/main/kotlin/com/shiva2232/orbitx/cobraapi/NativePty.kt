package com.shiva2232.orbitx.cobraapi

internal object NativePty {
    init {
        System.loadLibrary("cobra_pty")
    }

    @JvmStatic
    external fun start(
        shell: String,
        workingDirectory: String,
        environment: Array<String>,
        arguments: Array<String>,
        columns: Int,
        rows: Int,
    ): LongArray

    @JvmStatic
    external fun resize(masterFd: Int, processId: Int, columns: Int, rows: Int): Int

    @JvmStatic
    external fun signalProcessGroup(processId: Int, signal: Int): Int

    @JvmStatic
    external fun waitFor(processId: Int): Int
}
