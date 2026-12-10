# SPDX-License-Identifier: Apache-2.0
DEVICE_PATH := device/xiaomi/klee

# Inherit device configuration
$(call inherit-product, $(DEVICE_PATH)/device.mk)

# Device identifiers
PRODUCT_DEVICE := klee
PRODUCT_NAME := twrp_klee
PRODUCT_BRAND := POCO
PRODUCT_MODEL := 2511FPC34G
PRODUCT_MANUFACTURER := Xiaomi

PRODUCT_GMS_CLIENTID_BASE := android-xiaomi
