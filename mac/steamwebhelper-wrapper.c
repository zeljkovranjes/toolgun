/*
 * Steam's web helper under Wine on macOS.
 *
 * Steam's Chromium paints a black window under Wine on macOS unless it runs
 * with --disable-gpu --single-process, and Steam does not pass its own -cef-*
 * options on to it. toolgun puts this program in place of each
 * Steam/bin/cef/cef.win*\steamwebhelper.exe in its Wine prefix, with the real
 * helper beside it as steamwebhelper_real.exe (src/usecases/wine.odin). It
 * starts the real helper with those two flags in front of Steam's arguments
 * and ends with its exit code.
 *
 * Build (Homebrew's mingw-w64):
 *   x86_64-w64-mingw32-gcc -O2 -municode -mwindows -static \
 *     -o steamwebhelper-wrapper.exe steamwebhelper-wrapper.c
 */
#include <windows.h>
#include <stdlib.h>
#include <wchar.h>

#define FLAGS L"--disable-gpu --single-process"
#define REAL L"steamwebhelper_real.exe"

/* The command line without this program's own name. */
static const wchar_t *arguments(void)
{
	const wchar_t *line = GetCommandLineW();
	int quoted = 0;
	for (; *line && (quoted || *line != L' '); line++)
		if (*line == L'"')
			quoted = !quoted;
	while (*line == L' ')
		line++;
	return line;
}

int WINAPI wWinMain(HINSTANCE instance, HINSTANCE previous, PWSTR unused, int show)
{
	(void)instance, (void)previous, (void)unused, (void)show;

	wchar_t real[MAX_PATH];
	DWORD length = GetModuleFileNameW(NULL, real, MAX_PATH);
	wchar_t *slash = wcsrchr(real, L'\\');
	if (length == 0 || length >= MAX_PATH || !slash || (size_t)(slash + 1 - real) + wcslen(REAL) >= MAX_PATH)
		return 1;
	wcscpy(slash + 1, REAL);

	const wchar_t *rest = arguments();
	size_t size = wcslen(real) + wcslen(FLAGS) + wcslen(rest) + 8;
	wchar_t *command = calloc(size, sizeof(wchar_t));
	if (!command)
		return 1;
	_snwprintf(command, size, L"\"%ls\" %ls %ls", real, FLAGS, rest);

	STARTUPINFOW startup = {.cb = sizeof(startup)};
	PROCESS_INFORMATION process;
	if (!CreateProcessW(real, command, NULL, NULL, TRUE, 0, NULL, NULL, &startup, &process))
		return 1;
	WaitForSingleObject(process.hProcess, INFINITE);
	DWORD code = 1;
	GetExitCodeProcess(process.hProcess, &code);
	CloseHandle(process.hThread);
	CloseHandle(process.hProcess);
	return (int)code;
}
