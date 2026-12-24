#pragma once

// The input and display workers run independently of the Flutter event loop.
bool LinkInputBlocked();
bool LinkConsoleAllowed();
bool LinkDisplayActive();
bool LinkDisplayStandby();
