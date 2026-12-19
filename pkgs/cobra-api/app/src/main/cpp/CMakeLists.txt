cmake_minimum_required(VERSION 3.22.1)
project(cobra_pty C)

add_library(cobra_pty SHARED cobra_pty.c)
find_library(log-lib log)
target_link_libraries(cobra_pty ${log-lib})
