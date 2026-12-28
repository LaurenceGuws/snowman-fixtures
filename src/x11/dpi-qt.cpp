// Independent actual Qt/XCB first-client DPI witness. Never a product dependency.
#include <QGuiApplication>
#include <QScreen>
#include <QWindow>
#include <QtGui/qguiapplication_platform.h>
#include <xcb/xcb.h>
#include <cstdlib>
#include <cstdio>
#include <cmath>
#include <unistd.h>

int main(int argc, char **argv) {
    if (getppid() != 1 || !qEnvironmentVariableIsSet("DISPLAY"))
        return 2;
    QGuiApplication app(argc, argv);
    if (app.platformName() != "xcb" || !app.primaryScreen())
        return 3;
    QWindow window;
    window.setGeometry(0, 0, 64, 64);
    window.create();
    const auto dpr = window.devicePixelRatio();
    const auto screen = app.primaryScreen()->devicePixelRatio();
    if (std::abs(dpr - screen) > 0.001)
        return 4;
    const auto x11 = app.nativeInterface<QNativeInterface::QX11Application>();
    if (!x11 || !x11->connection())
        return 5;
    const auto geometry = xcb_get_geometry_reply(x11->connection(),
        xcb_get_geometry(x11->connection(), xcb_drawable_t(window.winId())), nullptr);
    if (!geometry)
        return 6;
    const int width = geometry->width, height = geometry->height;
    std::free(geometry);
    std::printf("{\"actor\":\"qt\",\"event\":\"qt_dpi\",\"t_ns\":0,\"a\":%lld,\"b\":%lld,\"d\":%lld,\"e\":0,\"width\":%d,\"height\":%d,\"fullscreen\":false}\n",
        std::llround(dpr * 1000), std::llround(screen * 1000),
        std::llround(app.primaryScreen()->logicalDotsPerInch() * 1000),
        width, height);
    std::fflush(stdout);
    return 0;
}
