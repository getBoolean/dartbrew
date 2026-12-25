#include <3ds.h>

#include <cstdio>

#include "link.h"

int main(int argc, char** argv) {
  gfxInitDefault();
  consoleInit(GFX_TOP, nullptr);
  const bool interrupt = argc == 3 && std::string(argv[1]) == "--interrupt";
  const bool automatic = argc == 4 && std::string(argv[1]) == "--auto" &&
                         std::string(argv[3]) == "two words";
  if ((interrupt || automatic) && ctr::ValidRunId(argv[2])) {
    if (!ctr::ScheduleLaunch(
            ctr::ReturnToLink(argv[2], ctr::LinkReturn::interrupted))) {
      gfxExit();
      return 1;
    }
    if (interrupt) {
      // Exercise an exit before normal teardown, without crashing the system.
      gfxExit();
      return 1;
    }
    printf("\n  Returning to dartbrew-link...\n");
    if (ctr::ScheduleLaunch(
            ctr::ReturnToLink(argv[2], ctr::LinkReturn::completed))) {
      gfxExit();
      return 0;
    }
    printf("Automatic return failed.\n");
  }
  printf("dartbrew-link return probe\n");
  for (int i = 0; i < argc; ++i) printf("argv[%d] %s\n", i, argv[i]);
  printf("A return to link   START exit\n");
  while (aptMainLoop()) {
    hidScanInput();
    if (hidKeysDown() & KEY_START) break;
    if (hidKeysDown() & KEY_A) {
      if (ctr::ScheduleLaunch({ctr::kLinkPath, {}})) break;
      printf("Could not set link target.\n");
    }
    gspWaitForVBlank();
  }
  gfxExit();
  return 0;
}
