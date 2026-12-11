cmake_minimum_required(VERSION 3.13)
project(fixturefaults C)
add_library(fixturefaults SHARED faults.c)
# Android 15 devices can have pages of 16 KB.
target_link_options(fixturefaults PRIVATE "-Wl,-z,max-page-size=16384")
