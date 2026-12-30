use quietdesk_core::gamepad::GamepadState;
use windows::Gaming::Input::{Gamepad, GamepadVibration};
use windows::Win32::System::WinRT::{RO_INIT_SINGLETHREADED, RoInitialize, RoUninitialize};

pub(super) struct Runtime;

impl Runtime {
    pub(super) fn start() -> windows::core::Result<Self> {
        unsafe { RoInitialize(RO_INIT_SINGLETHREADED)? };
        Ok(Self)
    }
}

impl Drop for Runtime {
    fn drop(&mut self) {
        unsafe { RoUninitialize() };
    }
}

pub(super) fn readings() -> windows::core::Result<Vec<(Gamepad, GamepadState)>> {
    let devices = Gamepad::Gamepads()?;
    Ok((0..devices.Size()?)
        .filter_map(|index| {
            let device = devices.GetAt(index).ok()?;
            let read = device.GetCurrentReading().ok()?;
            let state = GamepadState::mapped(
                read.Buttons.0,
                [read.LeftThumbstickX, read.LeftThumbstickY, read.RightThumbstickX, read.RightThumbstickY],
                [read.LeftTrigger, read.RightTrigger],
            );
            Some((device, state))
        })
        .collect())
}

pub(super) fn vibrate(device: &Gamepad, motors: [u8; 4]) -> bool {
    if motors != [0; 4] && !Gamepad::Gamepads().is_ok_and(|devices| devices.IndexOf(device, &mut 0).unwrap_or(false)) {
        return false;
    }
    let [left, right, left_trigger, right_trigger] = motors.map(|value| f64::from(value) / 255.0);
    device.SetVibration(GamepadVibration { LeftMotor: left, RightMotor: right, LeftTrigger: left_trigger, RightTrigger: right_trigger }).is_ok()
}
