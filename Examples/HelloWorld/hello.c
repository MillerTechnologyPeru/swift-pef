/* A window that says hello and counts seconds, using only Toolbox calls BlueBox serves.
 * Build with Retro68; see README.md. */
#include <Events.h>
#include <Fonts.h>
#include <NumberFormatting.h>
#include <Quickdraw.h>
#include <Windows.h>

#define SECONDS 15

int main(void)
{
    Rect bounds, frame, counter;
    WindowPtr window;
    Str255 digits;
    long start, shown = -1, elapsed;

    InitGraf(&qd.thePort);
    InitFonts();
    InitWindows();
    InitCursor();

    SetRect(&bounds, 120, 140, 520, 340);
    window = NewWindow(0, &bounds, "\pHello", true, documentProc, (WindowPtr)-1, true, 0);
    SetPort(window);

    SetRect(&frame, 0, 0, 400, 200);
    EraseRect(&frame);
    FrameRect(&frame);
    InsetRect(&frame, 4, 4);
    FrameRect(&frame);

    TextSize(24);
    MoveTo(100, 60);
    DrawString("\pHello, world!");
    TextSize(12);
    MoveTo(92, 90);
    DrawString("\pA PowerPC PEF running in BlueBox");

    SetRect(&frame, 170, 110, 230, 170);
    FrameOval(&frame);

    SetRect(&counter, 192, 130, 212, 150);
    start = TickCount();
    do {
        elapsed = (TickCount() - start) / 60;
        if (elapsed != shown) {
            shown = elapsed;
            EraseRect(&counter);
            NumToString(SECONDS - shown, digits);
            MoveTo(200 - StringWidth(digits) / 2, 145);
            DrawString(digits);
        }
    } while (elapsed < SECONDS && !Button());

    DisposeWindow(window);
    return 0;
}
