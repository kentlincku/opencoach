#pragma once
#include <stdint.h>
#include <stdbool.h>
typedef struct CoachSession CoachSession;
// Each session is confined to one serial executor. Text is borrowed UTF-8.
// A ticket is valid only for its issuing session and may finish once.
CoachSession * _Nonnull coach_v1_create(void);
void coach_v1_destroy(CoachSession * _Nonnull session);
uint64_t coach_v1_begin(CoachSession * _Nonnull session);
void coach_v1_cancel(CoachSession * _Nonnull session);
bool coach_v1_finish(CoachSession * _Nonnull session, uint64_t ticket);
bool coach_v1_english(const char * _Nonnull reply);
int32_t coach_v1_score(const char * _Nonnull target, const char * _Nonnull spoken);
