//! One native message loop. Rendering is always available during a nested
//! consent dialog, but state changes are serialized on the desktop controller.
use super::*;

struct WindowState {
    tray: tray::Tray,
    main: RefCell<Main>,
    pending: RefCell<VecDeque<(u32, WPARAM, LPARAM)>>,
}

fn queue_pending_event(pending: &mut VecDeque<(u32, WPARAM, LPARAM)>, message: u32, wparam: WPARAM, lparam: LPARAM) {
    // Consent may run a nested message pump. Coalesce wakeups only, never
    // discard canvas actions or changes to the active desktop.
    if message == WM_TIMER {
        pending.retain(|(kind, wp, _)| !(*kind == WM_TIMER && *wp == wparam));
    } else if matches!(message, WM_HOST_NOTICE | WM_DISPLAYCHANGE | WM_UPDATE_EVENT | desktop::WM_WORKSPACE | tray::REOPEN) {
        pending.retain(|(kind, _, _)| *kind != message);
    }
    pending.push_back((message, wparam, lparam));
}

impl Main {
    fn tray_model(&self) -> tray::Model {
        tray::Model {
            english: english(),
            requested: self.requested_share.is_some(),
            sessions: self.workspace_sessions().into_iter().map(|s| (s.id, device_display_name(&s.title))).collect(),
            guests: self
                .participants
                .iter()
                .map(|p| tray::Participant { id: p.id.to_string(), name: device_display_name(&p.name), controls: p.controls })
                .collect(),
        }
    }

    fn tray_apply(&mut self, action: tray::Action) {
        use quietdesk_workspace_protocol::Page;
        use tray::Action::*;
        let model = self.tray_model();
        if !model.valid(&action) {
            return;
        }
        if let Some(prompt) = model.confirmation(&action) {
            self.modal_prompt_open.store(true, Ordering::Release);
            let decision =
                unsafe { MessageBoxW(Some(self.window), PCWSTR(wide(prompt).as_ptr()), w!("QuietDesk"), MB_YESNO | MB_ICONQUESTION | MB_DEFBUTTON2) };
            self.modal_prompt_open.store(false, Ordering::Release);
            if decision != IDYES {
                return;
            }
        }
        match action {
            Show => {
                self.reopen_workspace();
            }
            Sharing => self.menu_page(Page::Sharing),
            Files => self.menu_page(Page::Files),
            Share(on) => {
                self.toggle_sharing();
                if on && self.requested_share.is_none() {
                    self.menu_page(Page::Sharing);
                }
            }
            Focus(ref id) | Disconnect(ref id) => {
                let _ = self.viewer_action(id, matches!(action, Disconnect(_)));
            }
            Remove(id) => {
                if let (Some(host), Ok(id)) = (&self.sharing, Uuid::parse_str(&id)) {
                    let _ = host.send(HostCommand::Participant(id, ParticipantAction::Remove));
                }
            }
            Quit => self.menu_quit(),
        }
    }
}

impl WindowState {
    fn tray_click(&self, event: LPARAM) {
        // TrackPopupMenu runs a nested message loop. Do not hold a RefCell
        // borrow while the menu is open. Validate the selected ID again.
        let Ok(model) = self.main.try_borrow().map(|main| main.tray_model()) else { return };
        if let Some(action) = self.tray.click(event, model) {
            self.tray_command(action);
        }
    }

    fn tray_command(&self, action: tray::Action) {
        if let Ok(mut main) = self.main.try_borrow_mut() {
            main.tray_apply(action);
        } else {
            return;
        }
        self.dispatch(desktop::WM_WORKSPACE, WPARAM(0), LPARAM(0));
    }

    fn dispatch(&self, message: u32, wparam: WPARAM, lparam: LPARAM) {
        let Ok(mut main) = self.main.try_borrow_mut() else {
            queue_pending_event(&mut self.pending.borrow_mut(), message, wparam, lparam);
            return;
        };
        let mut event = Some((message, wparam, lparam));
        while let Some((message, wparam, lparam)) = event {
            main.dispatch_event(message, wparam, lparam);
            event = self.pending.borrow_mut().pop_front();
        }
        main.tray_available = self.tray.refresh(main.account_share.sharing);
    }
}

unsafe extern "system" fn window_procedure(window: HWND, message: u32, wparam: WPARAM, lparam: LPARAM) -> LRESULT {
    unsafe {
        let default = || DefWindowProcW(window, message, wparam, lparam);
        let Some(state) = (GetWindowLongPtrW(window, GWLP_USERDATA) as *const WindowState).as_ref() else { return default() };
        if state.tray.explorer_restarted(message) {
            if let Ok(mut main) = state.main.try_borrow_mut() {
                main.tray_available = state.tray.refresh(main.account_share.sharing);
            }
            return LRESULT(0);
        }
        match message {
            WM_CLOSE => {}
            WM_POWERBROADCAST
                if matches!(wparam.0 as u32, PBT_APMPOWERSTATUSCHANGE | PBT_APMRESUMEAUTOMATIC | PBT_APMRESUMESUSPEND | PBT_APMRESUMECRITICAL) =>
            {
                state.dispatch(message, wparam, LPARAM(0));
                return LRESULT(1);
            }
            tray::REOPEN | desktop::WM_WORKSPACE | WM_DISPLAYCHANGE => state.dispatch(message, wparam, lparam),
            tray::CALLBACK if IsWindowEnabled(window).as_bool() => state.tray_click(lparam),
            tray::CALLBACK => {
                let _ = SetForegroundWindow(GetLastActivePopup(window));
            }
            WM_SYSCOMMAND if wparam.0 & 0xfff0 == tray::EXIT => state.tray_command(tray::Action::Quit),
            WM_ENDSESSION if wparam.0 != 0 => {
                crate::win::crash_report::normal_exit();
                state.tray.remove();
                return default();
            }
            WM_NCDESTROY => {
                SetWindowLongPtrW(window, GWLP_USERDATA, 0);
                return default();
            }
            WM_DESTROY => {
                state.tray.remove();
                let _ = KillTimer(Some(window), TIMER_UPDATE_TICK);
                let _ = KillTimer(Some(window), TIMER_WORKSPACE_TICK);
                PostQuitMessage(0);
            }
            #[cfg(test)]
            super::TEST_TOGGLE_SHARE => state.dispatch(message, wparam, lparam),
            WM_HOST_NOTICE
            | WM_UPDATE_EVENT
            | WM_TIMER
            | WM_CANVAS_RECORDS
            | WM_CANVAS_OPEN_DISPLAY
            | WM_CANVAS_CLOSED
            | WM_CAPS_PREFERENCE
            | WM_HUD_PREFERENCE
            | WM_ID_SECRET_REQUIRED => state.dispatch(message, wparam, lparam),
            _ => return default(),
        }
        LRESULT(0)
    }
}

/// Runs until an explicit quit, update or Windows sign-out.
pub fn run() {
    let apartment = unsafe { windows::Win32::System::Ole::OleInitialize(None) };
    if let Err(error) = unsafe { run_window() } {
        log::error!("the main window could not be created: {error}");
        unsafe { MessageBoxW(None, PCWSTR(wide(&format!("QuietDesk 无法启动：{error}")).as_ptr()), w!("QuietDesk"), MB_OK | MB_ICONERROR) };
    }
    if apartment.is_ok() {
        unsafe { windows::Win32::System::Ole::OleUninitialize() };
    }
    crate::win::crash_report::normal_exit();
}

unsafe fn run_window() -> windows::core::Result<()> {
    unsafe {
        let background = std::env::args_os().nth(1).is_some_and(|arg| arg == startup::BACKGROUND);
        let class_name = concat!(env!("QUIETDESK_WINDOWS_APP_ID"), ".Main");
        let Some(_instance_lock) = tray::Instance::acquire(class_name, background)? else { return Ok(()) };
        let class_name = wide(class_name);
        let class = PCWSTR(class_name.as_ptr());
        start_logging();
        let instance: HINSTANCE = GetModuleHandleW(None)?.into();
        let definition = WNDCLASSEXW {
            cbSize: size_of::<WNDCLASSEXW>() as u32,
            lpfnWndProc: Some(window_procedure),
            hInstance: instance,
            hIcon: LoadIconW(Some(instance), PCWSTR(1 as _)).unwrap_or_default(),
            hCursor: LoadCursorW(None, IDC_ARROW)?,
            lpszClassName: class,
            ..Default::default()
        };
        if RegisterClassExW(&definition) == 0 {
            return Err(windows::core::Error::from_thread());
        }
        // This top-level, hidden HWND receives tray, power and display events.
        // The Tauri child owns the only workspace window.
        let window = CreateWindowExW(WS_EX_TOOLWINDOW, class, w!("QuietDesk"), WS_POPUP, 0, 0, 0, 0, None, None, Some(instance), None)?;
        let settings = Settings::load();
        crate::win::localization::initialize(&settings.language);
        crate::win::outbound_proxy::install(&settings);
        crate::win::account_routes::set_prefer_lan_direct(settings.prefer_lan_direct);
        let mut updater = crate::win::update::WindowUpdater::new();
        updater.config.channel = settings.update_channel;
        let post_update_options = updater.apply_startup_result();
        let host_activity = Arc::new(HostActivity::default());
        host_activity.set_lock_on_disconnect(settings.lock_on_disconnect);
        host_activity.set_privacy_curtain(settings.privacy_curtain);
        let mut main = Main {
            desktop: None,
            tray_available: false,
            window,
            notice: RefCell::new(None),
            detached: None,
            transfer_active: false,
            local_identity: local_device_id().map(|id| DeviceIdentity { id, name: device_display_name(&computer_name()) }),
            viewer_name: None,
            extension_tools: Default::default(),
            annotations: Default::default(),
            talk_pressed: None,
            participants: Vec::new(),
            host_input_pending: false,
            note_offers: Default::default(),
            session_status: String::new(),
            host_status: L::not_sharing.text().into(),
            lock_next: false,
            host_effects: Default::default(),
            auto_reconnect: watch::Sender::new(settings.auto_reconnect),
            settings,
            displays: Vec::new(),
            active_display: None,
            host_activity,
            modal_prompt_open: AtomicBool::new(false),
            runtime: network_runtime(),
            requested_share: None,
            host_power: Default::default(),
            share_recovery: None,
            sharing: None,
            listener_options: None,
            end_lock: None,
            notices: Arc::default(),
            file_grants: Vec::new(),
            viewers: Vec::new(),
            updater,
            startup: Startup::Off,
            account: AccountSlot::for_gui(),
            account_ui: crate::win::account_ui::Ui::default(),
            directory: Default::default(),
            account_share: ShareState::default(),
        };
        main.account.share_passwords().replace(&main.settings.share_passwords);
        main.initialize_services();
        let resume_source = ResumeSource::for_launch(background, main.startup, post_update_options.as_ref().is_some_and(|options| options.resume_host_sharing));
        if let Some(access) = ShareAccess::resume(&main.settings, main.local_identity.as_ref().map(|device| device.id), resume_source)
            && let Some(recovery) = ShareRecovery::for_launch(resume_source, &main.settings)
        {
            main.requested_share = Some(access);
            main.share_recovery = Some(recovery);
        } else if main.settings.auto_share && DesktopLease::acquire().initial_status().is_ok() {
            let auto_access = if main.settings.host_code.is_none() && main.settings.account_configured {
                Some(ShareAccess::Account(None))
            } else if main.saved_host_key().is_some() {
                Some(ShareAccess::Pairing)
            } else {
                None
            };
            if let Some(access) = auto_access {
                main.requested_share = Some(access);
                main.share_recovery = Some(ShareRecovery::ready());
            }
        }
        if main.settings.account_configured || matches!(main.requested_share, Some(ShareAccess::Account(_))) {
            main.ensure_account();
        }

        let state = Box::new(WindowState { tray: tray::Tray::new(window, definition.hIcon), main: RefCell::new(main), pending: RefCell::default() });
        SetWindowLongPtrW(window, GWLP_USERDATA, std::ptr::from_ref(state.as_ref()) as isize);
        if SetTimer(Some(window), TIMER_UPDATE_TICK, 5000, None) == 0 || SetTimer(Some(window), TIMER_WORKSPACE_TICK, 750, None) == 0 {
            let error = windows::core::Error::from_thread();
            let _ = DestroyWindow(window);
            return Err(error);
        }
        {
            let mut main = state.main.borrow_mut();
            main.resume_sharing();
            let minimize = background || post_update_options.is_some_and(|options| options.minimize_on_launch);
            main.tray_available = state.tray.refresh(main.account_share.sharing);
            let visible = !minimize || !main.tray_available;
            main.start_workspace(visible);
        }
        let mut msg = MSG::default();
        while GetMessageW(&mut msg, None, 0, 0).0 > 0 {
            if canvas::dialog_message(&msg) {
                continue;
            }
            let _ = TranslateMessage(&msg);
            DispatchMessageW(&msg);
        }
        if IsWindow(Some(window)).as_bool() {
            let _ = DestroyWindow(window);
        }
        let mut main = state.main.into_inner();
        main.host_power.refresh(false, main.settings.prevent_sleep_on_external_power);
        main.sharing = None;
        main.updater.shutdown();
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn nested_approvals_keep_canvas_events_and_coalesce_repeated_wakeups() {
        let mut pending = VecDeque::new();
        queue_pending_event(&mut pending, WM_CANVAS_CLOSED, WPARAM(1), LPARAM(0));
        queue_pending_event(&mut pending, WM_CANVAS_CLOSED, WPARAM(2), LPARAM(0));
        queue_pending_event(&mut pending, WM_TIMER, WPARAM(TIMER_WORKSPACE_TICK), LPARAM(0));
        queue_pending_event(&mut pending, WM_TIMER, WPARAM(TIMER_UPDATE_TICK), LPARAM(0));
        queue_pending_event(&mut pending, WM_TIMER, WPARAM(TIMER_WORKSPACE_TICK), LPARAM(1));
        queue_pending_event(&mut pending, WM_HOST_NOTICE, WPARAM(0), LPARAM(0));
        queue_pending_event(&mut pending, WM_HOST_NOTICE, WPARAM(0), LPARAM(1));

        let items: Vec<_> = pending.into_iter().map(|(msg, wp, lp)| (msg, wp.0, lp.0)).collect();
        assert_eq!(
            items,
            vec![
                (WM_CANVAS_CLOSED, 1, 0),
                (WM_CANVAS_CLOSED, 2, 0),
                (WM_TIMER, TIMER_UPDATE_TICK, 0),
                (WM_TIMER, TIMER_WORKSPACE_TICK, 1),
                (WM_HOST_NOTICE, 0, 1),
            ]
        );
    }
}
