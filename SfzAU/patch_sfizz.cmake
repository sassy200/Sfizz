# Disk streaming source; sfizz-streaming.patch wires it in.
file(COPY "${CMAKE_CURRENT_LIST_DIR}/streaming/SfzauStream.h"
  DESTINATION "${CMAKE_CURRENT_LIST_DIR}/sfizz/src/sfizz")

# Adds load progress (0...1000) to the sfizz checkout. Safe to run repeatedly.
set(SYNTH "${CMAKE_CURRENT_LIST_DIR}/sfizz/src/sfizz/Synth.cpp")
file(READ "${SYNTH}" code)

function(patch anchor replacement)
  string(FIND "${code}" "${anchor}" at)
  if(at EQUAL -1)
    message(FATAL_ERROR "sfizz changed, progress patch no longer fits at: ${anchor}")
  endif()
  string(REPLACE "${anchor}" "${replacement}" code "${code}")
  set(code "${code}" PARENT_SCOPE)
endfunction()

if(NOT code MATCHES "sfzauLoadPermille")
  patch([=[#include <utility>
]=] [=[#include <utility>
#include <atomic>
static std::atomic<int> sfzauPermille { 0 };
extern "C" int sfzauLoadPermille() { return sfzauPermille.load(); }
extern "C" void sfzauResetLoadProgress() { sfzauPermille.store(0); }
]=])
  # Streaming spends its time reading headers per region; RAM mode in the preload loop.
  patch([=[    while (currentRegionIndex < currentRegionCount) {
        Layer& layer]=] [=[    const size_t sfzauRegionShare = filePool.getRamLoading() ? 200 : 900;
    while (currentRegionIndex < currentRegionCount) {
        sfzauPermille.store(static_cast<int>(sfzauRegionShare * currentRegionIndex / currentRegionCount));
        Layer& layer]=])
  patch([=[    for (const auto& toLoad: filesToLoad)
        filePool.preloadFile(toLoad.first, toLoad.second);
]=] [=[    size_t sfzauDone = 0;
    for (const auto& toLoad: filesToLoad) {
        filePool.preloadFile(toLoad.first, toLoad.second);
        sfzauPermille.store(static_cast<int>(sfzauRegionShare
            + (1000 - sfzauRegionShare) * ++sfzauDone / filesToLoad.size()));
    }
]=])
  file(WRITE "${SYNTH}" "${code}")
endif()
