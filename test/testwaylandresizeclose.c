#include <SDL3/SDL.h>

#include <stdio.h>
#include <stdlib.h>

static bool redraw(SDL_Window *window)
{
    SDL_Surface *surface = SDL_GetWindowSurface(window);
    return surface && SDL_FillSurfaceRect(surface, NULL, SDL_MapSurfaceRGB(surface, 32, 64, 96)) &&
           SDL_UpdateWindowSurface(window);
}

int main(void)
{
    if (!SDL_Init(SDL_INIT_VIDEO)) {
        fprintf(stderr, "SDL_Init: %s\n", SDL_GetError());
        return 1;
    }

    SDL_Window *window = SDL_CreateWindow("BSDL resize close probe", 320, 240,
                                          SDL_WINDOW_RESIZABLE);
    if (!window) {
        fprintf(stderr, "SDL_CreateWindow: %s\n", SDL_GetError());
        SDL_Quit();
        return 1;
    }

    if (!redraw(window)) {
        fprintf(stderr, "present initial window: %s\n", SDL_GetError());
        SDL_DestroyWindow(window);
        SDL_Quit();
        return 1;
    }

    puts("RESIZE_CLOSE_READY");
    fflush(stdout);

    const char *coalesce_setting = SDL_getenv("BSDL_TEST_RESIZE_COALESCE");
    const bool coalesce = coalesce_setting && SDL_strcmp(coalesce_setting, "1") == 0;
    const char *no_change_setting = SDL_getenv("BSDL_TEST_RESIZE_NO_CHANGE");
    const bool no_change = no_change_setting && SDL_strcmp(no_change_setting, "1") == 0;
    const int expected_width = coalesce ? SDL_atoi(SDL_getenv("BSDL_EXPECTED_RESIZE_WIDTH")) : 0;
    Uint64 coalesce_deadline = 0;
    const Uint64 no_change_deadline = no_change ? SDL_GetTicks() + 1200 : 0;
    int latest_width = 320;
    int latest_height = 240;
    unsigned int resize_events = 0;
    const Uint64 deadline = SDL_GetTicks() + 15000;
    SDL_Event event;
    while (SDL_GetTicks() < deadline) {
        while (SDL_PollEvent(&event)) {
            if (event.type == SDL_EVENT_WINDOW_RESIZED && event.window.windowID == SDL_GetWindowID(window)) {
                latest_width = event.window.data1;
                latest_height = event.window.data2;
                if (latest_width != 320 || latest_height != 240) {
                    ++resize_events;
                    if (!coalesce && !no_change) {
                        printf("RESIZE_CLOSE_DESTROY size=%dx%d\n", latest_width, latest_height);
                        fflush(stdout);
                        SDL_DestroyWindow(window);
                        SDL_Quit();
                        return 0;
                    }
                }
                if (coalesce && !coalesce_deadline) {
                    coalesce_deadline = SDL_GetTicks() + 1500;
                }
                if (!redraw(window)) {
                    fprintf(stderr, "present resized window: %s\n", SDL_GetError());
                    SDL_DestroyWindow(window);
                    SDL_Quit();
                    return 1;
                }
            }
        }
        if (coalesce_deadline && SDL_GetTicks() >= coalesce_deadline) {
            if (latest_width != expected_width || latest_height != 240 || resize_events < 1) {
                fprintf(stderr, "did not apply final coalesced size: got %dx%d after %u resize events\n",
                        latest_width, latest_height, resize_events);
                SDL_DestroyWindow(window);
                SDL_Quit();
                return 3;
            }
            printf("RESIZE_COALESCE_DESTROY size=%dx%d events=%u\n",
                   latest_width, latest_height, resize_events);
            fflush(stdout);
            SDL_DestroyWindow(window);
            SDL_Quit();
            return 0;
        }
        if (no_change_deadline && SDL_GetTicks() >= no_change_deadline) {
            if (latest_width != 320 || latest_height != 240) {
                fprintf(stderr, "no-size gesture ended at %dx%d after %u resize events\n",
                        latest_width, latest_height, resize_events);
                SDL_DestroyWindow(window);
                SDL_Quit();
                return 4;
            }
            printf("RESIZE_NO_CHANGE_PASS size=320x240 events=%u\n", resize_events);
            fflush(stdout);
            SDL_DestroyWindow(window);
            SDL_Quit();
            return 0;
        }
        SDL_Delay(1);
    }

    fprintf(stderr, "timed out waiting for interactive resize: %s\n", SDL_GetError());
    SDL_DestroyWindow(window);
    SDL_Quit();
    return 2;
}
