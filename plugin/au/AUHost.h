#pragma once

#include <clap/host.h>

#ifdef __cplusplus
#include <AudioUnitSDK/AUUtility.h>

// Editor callbacks and non-render AU calls may be on different threads.
// The two can nest (e.g. a host saves a preset when the editor changes).
ausdk::AUMutex &auEditorMutex(const clap_host_t *host);

extern "C" {
#endif

// Only bracket actual engine mutations. Drawing the UI must never interrupt
// audio, and host notifications can synchronously invoke other AU operations.
void au_begin_engine_edit(const clap_host_t *host);
void au_end_engine_edit(const clap_host_t *host);

#ifdef __cplusplus
}
#endif
