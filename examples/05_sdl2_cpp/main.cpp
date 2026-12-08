// Example 05: C++17 + STL + SDL2 + Base MXU 1.0 + Vivante GC200 cross-compiled via rs97-zig-sdk
#include <iostream>
#include <string>
#include <vector>
#include <cstring>
#include <SDL2/SDL.h>
#include "rs97_mxu.h"
#include "libgc200.h"

int main(int argc, char **argv) {
    rs97_mxu_enable();

    bool smoke = false;
    for (int i = 1; i < argc; i++) {
        if (std::strcmp(argv[i], "--smoke") == 0) smoke = true;
    }

    SDL_version v{};
    SDL_GetVersion(&v);

    // Exercise C++17 STL + Base MXU 1.0 D16MAC
    alignas(4) const int16_t a[4] = { 10, -20, 30, -40 };
    alignas(4) const int16_t b[4] = { 2, 3, -4, -5 };
    // 20 - 60 - 120 + 200 = 40
    int32_t dot = rs97_mxu_dot_i16(a, b, 4);

    std::vector<int> xs = { 1, 2, 3, 4 };
    int sum = 0;
    for (int x : xs) sum += x;

    uint32_t gc_model = 0;
    if (gc200_ctx_t *gpu = gc200_open()) {
        struct gc200_info info{};
        if (gc200_get_info(gpu, &info) == 0) gc_model = info.model;
        gc200_close(gpu);
    }

    if (smoke) {
        std::string status = (dot == 40 && sum == 10) ? "PASS" : "FAIL";
        std::cout << "RS97-EXAMPLE-05 " << status
                  << " SDL2=" << (int)v.major << "." << (int)v.minor << "." << (int)v.patch
                  << " dot=" << dot << " sum=" << sum
                  << " gc200=0x" << std::hex << gc_model << std::dec << "\n";
        return (dot == 40 && sum == 10) ? 0 : 1;
    }

    if (SDL_Init(SDL_INIT_VIDEO) != 0) return 1;
    SDL_Window *win = SDL_CreateWindow("RS97 C++17 SDL2", 0, 0, 320, 480, SDL_WINDOW_SHOWN);
    SDL_Renderer *ren = win ? SDL_CreateRenderer(win, -1, SDL_RENDERER_ACCELERATED) : nullptr;
    if (!ren && win) ren = SDL_CreateRenderer(win, -1, 0);

    bool running = (ren != nullptr);
    int tick = 0;
    while (running) {
        SDL_Event ev;
        while (SDL_PollEvent(&ev)) {
            if (ev.type == SDL_QUIT) running = false;
            if (ev.type == SDL_KEYDOWN) {
                if (ev.key.keysym.sym == SDLK_RETURN || ev.key.keysym.sym == SDLK_ESCAPE)
                    running = false;
            }
        }
        SDL_SetRenderDrawColor(ren, 16, 28, 22, 255);
        SDL_RenderClear(ren);
        SDL_Rect r{ 40 + (tick % 160), 180, 80, 120 };
        SDL_SetRenderDrawColor(ren, 80, 220, 140, 255);
        SDL_RenderFillRect(ren, &r);
        SDL_RenderPresent(ren);
        SDL_Delay(16);
        tick += 2;
    }

    if (ren) SDL_DestroyRenderer(ren);
    if (win) SDL_DestroyWindow(win);
    SDL_Quit();
    return 0;
}
