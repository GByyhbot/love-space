package cn.iepose.lovespace.love_space

import android.content.pm.PackageManager
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * B2 权限回调与 Android 14+ 部分照片授权纯逻辑单测。
 */
class PermissionRequestGateTest {

    @Test
    fun locationPermission2871_rejectsFuzzyCoarseOnlyAndAcceptsFine() {
        val perms = arrayOf(
            "android.permission.ACCESS_FINE_LOCATION",
            "android.permission.ACCESS_COARSE_LOCATION",
        )
        // 仅大致位置（fine denied, coarse granted）-> 必须 false
        assertFalse(
            PermissionRequestGate.isGranted(
                2871,
                perms,
                intArrayOf(PackageManager.PERMISSION_DENIED, PackageManager.PERMISSION_GRANTED),
            ),
        )
        // 精确定位授予 -> true
        assertTrue(
            PermissionRequestGate.isGranted(
                2871,
                perms,
                intArrayOf(PackageManager.PERMISSION_GRANTED, PackageManager.PERMISSION_GRANTED),
            ),
        )
        // 空取消数组 -> false
        assertFalse(PermissionRequestGate.isGranted(2871, emptyArray(), intArrayOf()))
    }

    @Test
    fun backgroundAndNotification_followExactGrantResults() {
        assertFalse(
            PermissionRequestGate.isGranted(
                2872,
                arrayOf("android.permission.ACCESS_BACKGROUND_LOCATION"),
                intArrayOf(PackageManager.PERMISSION_DENIED),
            ),
        )
        assertTrue(
            PermissionRequestGate.isGranted(
                2872,
                arrayOf("android.permission.ACCESS_BACKGROUND_LOCATION"),
                intArrayOf(PackageManager.PERMISSION_GRANTED),
            ),
        )
        assertFalse(
            PermissionRequestGate.isGranted(
                2873,
                arrayOf("android.permission.POST_NOTIFICATIONS"),
                intArrayOf(PackageManager.PERMISSION_DENIED),
            ),
        )
        assertTrue(
            PermissionRequestGate.isGranted(
                2873,
                arrayOf("android.permission.POST_NOTIFICATIONS"),
                intArrayOf(PackageManager.PERMISSION_GRANTED),
            ),
        )
    }

    @Test
    fun photoPermissionGate_handlesAndroid14PartialAndLegacySdks() {
        // Android 14+ (34): 选「部分照片」-> partial（不误判 denied）
        assertEquals(
            "partial",
            PhotoPermissionGate.computeStatus(
                sdkInt = 34,
                readImages = false,
                accessMediaLocation = false,
                readExternalStorage = false,
                readVisualSelected = true,
            ),
        )
        // Android 14+ 全授权
        assertEquals(
            "granted",
            PhotoPermissionGate.computeStatus(
                sdkInt = 34,
                readImages = true,
                accessMediaLocation = true,
                readExternalStorage = false,
                readVisualSelected = true,
            ),
        )
        // Android 14+ 拒绝
        assertEquals(
            "denied",
            PhotoPermissionGate.computeStatus(
                sdkInt = 34,
                readImages = false,
                accessMediaLocation = false,
                readExternalStorage = false,
                readVisualSelected = false,
            ),
        )
        // Android 13 (33) 无 partial
        assertEquals(
            "granted",
            PhotoPermissionGate.computeStatus(
                sdkInt = 33,
                readImages = true,
                accessMediaLocation = true,
                readExternalStorage = false,
                readVisualSelected = false,
            ),
        )
        // Android 11 (30)
        assertEquals(
            "granted",
            PhotoPermissionGate.computeStatus(
                sdkInt = 30,
                readImages = false,
                accessMediaLocation = true,
                readExternalStorage = true,
                readVisualSelected = false,
            ),
        )
    }
}
