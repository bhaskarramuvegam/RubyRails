# Redmine Parent to Child Update - Hooks

module RedmineParentToChildUpdate
  class Hooks < Redmine::Hook::ViewListener
    include Rails.application.routes.url_helpers

    # ─── 1. NEW-ISSUE FORM ────────────────────────────────────────────────────
    # We only inject the shared CSS here.  The blocking form-level popup has been
    # removed because it was unreliable: the popup HTML was rendered based on the
    # tracker selected at page-load time, so it never appeared when the user
    # switched to a CR tracker after the form loaded.  All child-creation is now
    # handled by the show-page popup (hook #3 below).
    def view_issues_form_details_bottom(context = {})
      issue = context[:issue]
      return unless issue.parent_child_update_enabled?
      return if issue.parent_id.present?

      css = <<~CSS
        <style type='text/css'>
          .child-creation-modal { display:none; position:fixed; z-index:9999; left:0; top:0;
            width:100%; height:100%; background-color:rgba(0,0,0,0.5); font-family:Arial,sans-serif; }
          .child-creation-content { background:#fff; margin:6% auto; padding:24px;
            border:1px solid #888; width:540px; max-width:95%; border-radius:5px;
            box-shadow:0 4px 12px rgba(0,0,0,0.2); max-height:85vh; overflow-y:auto; }
          .child-creation-content h3 { margin-top:0; color:#333; }
          .child-creation-content label { font-weight:bold; }
          .child-creation-buttons { text-align:center; margin-top:20px; }
          .child-creation-buttons button { padding:10px 22px; margin:0 6px; font-size:14px;
            border-radius:3px; cursor:pointer; }
          .child-creation-buttons button.yes-btn { background:#4CAF50; color:#fff; border-color:#45a049; }
          .child-creation-buttons button.yes-btn:hover { background:#45a049; }
          .child-creation-buttons button.no-btn { background:#f44336; color:#fff; border-color:#da190b; }
          .child-creation-buttons button.no-btn:hover { background:#da190b; }
          .child-req-field { margin-bottom:12px; }
          .child-req-field label { display:block; font-size:13px; margin-bottom:4px; color:#444; }
          .child-req-field input, .child-req-field select {
            width:100%; padding:7px; font-size:13px; box-sizing:border-box; }
          .pcu-subtask-btn { display:inline-flex; align-items:center; gap:2px;
            background:none; color:#1976D2 !important; border:none; border-radius:0;
            padding:0; font-size:0.9em; cursor:pointer; text-decoration:none !important;
            margin-right:8px; vertical-align:middle; white-space:nowrap; font-weight:bold; }
          .pcu-subtask-btn:hover { color:#0d47a1 !important; text-decoration:underline !important; }
        </style>
      CSS
      css.html_safe
    end

    # ─── 2. AFTER NEW ISSUE SAVED ─────────────────────────────────────────────
    # Schedule the show-page popup for trackers ticked in plugin settings
    # (default: Change Request, User Story, Customer Feedback, Internal Improvement, Bug).
    # We no longer process create_child / create_additional_tasks params here
    # because child creation now happens via AJAX from the show-page popup —
    # that path supports required custom fields and gives the user proper feedback.
    def controller_issues_new_after_save(context = {})
      issue      = context[:issue]
      controller = context[:controller]

      return unless issue.persisted?
      return unless issue.parent_child_update_enabled?
      return unless issue.tracker
      # Never auto-popup for issues that already have a parent (child issues)
      return if issue.parent_id.present?
      return unless RedmineParentToChildUpdate.auto_popup_tracker_ids.include?(issue.tracker_id.to_s)
      return unless controller && controller.session

      controller.session[:redmine_parent_to_child_show_prompt_for] = issue.id.to_i

      debug_logging = begin
        Setting.plugin_redmine_parent_to_child_update['enable_logging'] == '1'
      rescue
        false
      end
      Rails.logger.info("Parent to Child: Scheduled show-page popup for issue ##{issue.id}") if debug_logging
    end

    # ─── 3. ISSUE SHOW PAGE ───────────────────────────────────────────────────
    # Renders the child-creation modal on EVERY issue show page (hidden by default).
    # Opens two ways:
    #   a) Auto-open after CR creation (session key set in hook #2)
    #   b) User clicks "➕ Create Child" button injected next to Redmine's "+ ADD"
    def view_issues_show_details_bottom(context = {})
      issue      = context[:issue]
      controller = context[:controller]
      hook_view  = context[:hook_caller]   # the issue page; builds the popup logo URLs

      return unless issue.parent_child_update_enabled?
      return unless controller && controller.session
      return unless User.current.allowed_to?(:add_issues, issue.project)

      # ── Auto-open flag — consume session key BEFORE any early returns ────────
      # Must delete here so the key is never left dangling if we return early.
      scheduled_id = controller.session.delete(:redmine_parent_to_child_show_prompt_for)
      auto_open    = scheduled_id.to_i == issue.id.to_i

      # ── Filter tracker dropdown by per-parent-tracker plugin setting ─────────
      trackers_map    = Setting.plugin_redmine_parent_to_child_update['popup_child_trackers_by_parent'] || {}
      child_filter    = trackers_map[issue.tracker.id.to_s].to_s
                          .split(',').map(&:strip).reject(&:empty?)
      trackers = issue.available_child_trackers
      trackers = trackers.select { |t| child_filter.any? { |n| n.casecmp(t.name) == 0 } } if child_filter.any?
      return if trackers.empty? && !auto_open

      safe_subject      = ERB::Util.html_escape(issue.subject.to_s)
      safe_tracker_name = ERB::Util.html_escape(issue.tracker.name.to_s)

      output = +""

      # ── Read appearance settings ──────────────────────────────────────────────
      _pcu_cfg = Setting.plugin_redmine_parent_to_child_update rescue {}

      # Font size — clamp to 10–24 px
      _raw_fs  = _pcu_cfg['popup_font_size'].to_f
      _base_fs = _raw_fs.between?(10, 24) ? _raw_fs : 12.5

      # Footer gradient
      _raw_fc   = _pcu_cfg['popup_footer_color'].to_s
      _fc_parts = _raw_fc.split(',').map(&:strip).select { |c| c.match?(/\A#[0-9a-fA-F]{3,6}\z/) }
      _fc1 = _fc_parts[0].presence || '#f8fafc'
      _fc2 = _fc_parts[1].presence || '#eff6ff'

      # ── Modal CSS ─────────────────────────────────────────────────────────────
      output << "<style type='text/css'>"
      # CSS custom properties — all popup sizes derive from --pcu-fs
      output << "#pcu-child-modal{--pcu-fs:#{_base_fs}px;"
      output << "  --pcu-fs-sm:calc(var(--pcu-fs) * 0.85);"
      output << "  --pcu-fs-lg:calc(var(--pcu-fs) * 1.1);"
      output << "  --pcu-fs-h3:calc(var(--pcu-fs) * 1.15);}"
      # Google Inter font for modern look
      output << "@import url('https://fonts.googleapis.com/css2?family=Inter:wght@400;500;600;700&display=swap');"
      # Backdrop
      output << "#pcu-child-modal{"
      output << "  display:none;position:fixed;z-index:99999;left:0;top:0;"
      output << "  width:100%;height:100%;"
      output << "  background:rgba(15,23,42,0.6);backdrop-filter:blur(4px);"
      output << "  font-family:'Inter',system-ui,-apple-system,sans-serif;overflow:visible;"
      output << "  animation:pcuFadeIn 0.18s ease;}"
      output << "@keyframes pcuFadeIn{from{opacity:0}to{opacity:1}}"
      # Modal box
      output << "#pcu-child-modal .pcu-modal-box{"
      output << "  background:#fff;margin:1.5% auto;padding:0;"
      output << "  border-radius:12px;width:1380px;max-width:98%;"
      output << "  box-shadow:0 20px 60px rgba(0,0,0,0.18),0 4px 16px rgba(0,0,0,0.1);"
      output << "  max-height:96vh;overflow:visible;border:1px solid rgba(0,0,0,0.06);"
      output << "  animation:pcuSlideUp 0.2s ease;}"
      # Scroll the modal body instead so the box itself stays overflow:visible,
      # allowing jstoolbar table/colour pickers to escape the modal boundary.
      output << "#pcu-child-modal .pcu-modal-body{max-height:calc(96vh - 120px);overflow-y:auto;}"
      output << "@keyframes pcuSlideUp{from{transform:translateY(16px);opacity:0.6}to{transform:translateY(0);opacity:1}}"
      # Header
      raw_hdr = (Setting.plugin_redmine_parent_to_child_update['popup_header_color'] rescue nil).to_s
      hdr_parts  = raw_hdr.split(',').map(&:strip).select { |c| c.match?(/\A#[0-9a-fA-F]{3,6}\z/) }
      hdr_color1 = hdr_parts[0].presence || '#eff6ff'
      hdr_color2 = hdr_parts[1].presence || '#dbeafe'
      output << ".pcu-modal-header{"
      output << "  display:flex;align-items:center;justify-content:space-between;"
      output << "  padding:14px 24px;border-bottom:2px solid #e2e8f0;"
      output << "  background:linear-gradient(135deg,#{hdr_color1} 0%,#{hdr_color2} 100%);"
      output << "  border-radius:12px 12px 0 0;}"
      # Title in royal blue; the ID and !important keep theme heading styles from overriding it
      output << "#pcu-child-modal .pcu-modal-header h3{margin:0;color:#1d4ed8 !important;font-size:var(--pcu-fs-h3);"
      output << "  font-weight:700;letter-spacing:0.01em;}"
      output << ".pcu-modal-close-x{background:rgba(30,58,138,0.08);border:1px solid #bfdbfe;"
      output << "  font-size:15px;cursor:pointer;color:#1e40af;line-height:1;padding:4px 9px;"
      output << "  border-radius:6px;font-weight:700;transition:all 0.15s;}"
      output << ".pcu-modal-close-x:hover{background:#dbeafe;color:#1e3a8a;border-color:#93c5fd;}"
      # Header with the clipboard logo, a thin divider and the title (the X stays on the right)
      output << ".pcu-modal-header.pcu-head-logo{padding:8px 24px;}"
      output << ".pcu-modal-title{display:flex;align-items:center;gap:12px;min-width:0;}"
      # Body
      output << ".pcu-modal-body{padding:20px 24px 12px;}"
      # Description banner
      output << "#pcu-child-modal .pcu-desc{"
      output << "  color:#475569;font-size:var(--pcu-fs);margin-bottom:14px;padding:10px 14px;"
      output << "  background:#f8fafc;border-left:3px solid #3b82f6;border-radius:0 6px 6px 0;"
      output << "  line-height:1.5;}"
      # Parent issue name in that line: color / bold / italic / size / font from Settings → General
      output << "#pcu-child-modal .pcu-desc strong{#{RedmineParentToChildUpdate.parent_name_css(_pcu_cfg)}}"
      # Top row: tracker + subject
      output << ".pcu-top-row{display:grid;grid-template-columns:1fr 2fr;gap:14px;margin-bottom:14px;"
      output << "  padding-bottom:14px;border-bottom:1px solid #f1f5f9;}"
      # Fields grid
      output << "#pcu-required-fields{display:grid;grid-template-columns:repeat(4,1fr);gap:12px 16px;align-items:start;}"
      output << "#pcu-required-fields .pcu-field-full{grid-column:1/-1;}"
      # Section label style
      output << "#pcu-child-modal .pcu-section-label{"
      output << "  font-size:10px;font-weight:700;text-transform:uppercase;letter-spacing:0.08em;"
      output << "  color:#94a3b8;margin:12px 0 6px;grid-column:1/-1;}"
      # Labels
      output << "#pcu-child-modal label,#pcu-child-modal .child-req-field label{"
      output << "  font-weight:500;font-size:var(--pcu-fs-sm);display:block;margin-bottom:4px;"
      output << "  color:#374151;letter-spacing:0.01em;}"
      # All inputs / selects / textareas
      output << "#pcu-child-modal select,"
      output << "#pcu-child-modal input[type=text],"
      output << "#pcu-child-modal input[type=number],"
      output << "#pcu-child-modal input[type=date]{"
      output << "  width:100%;padding:7px 10px;font-size:var(--pcu-fs);line-height:1.4;"
      output << "  box-sizing:border-box;height:auto;min-height:34px;"
      output << "  border:1.5px solid #e2e8f0;border-radius:7px;margin-top:0;"
      output << "  background:#fff;color:#1e293b;transition:border-color 0.15s,box-shadow 0.15s;"
      output << "  font-family:inherit;vertical-align:middle;overflow:visible;"
      output << "  white-space:nowrap;text-overflow:ellipsis;}"
      output << "#pcu-child-modal select{"
      output << "  padding-right:24px;appearance:auto;-webkit-appearance:auto;}"
      output << "#pcu-child-modal select:focus,"
      output << "#pcu-child-modal input[type=text]:focus,"
      output << "#pcu-child-modal input[type=number]:focus,"
      output << "#pcu-child-modal input[type=date]:focus{"
      output << "  outline:none;border-color:#3b82f6;box-shadow:0 0 0 3px rgba(59,130,246,0.12);}"
      output << "#pcu-child-modal select:hover:not(:disabled),"
      output << "#pcu-child-modal input:hover:not(:disabled){"
      output << "  border-color:#94a3b8;}"
      # Readonly / disabled fields — lighter tint so text stays readable
      output << "#pcu-child-modal input:disabled,#pcu-child-modal select:disabled,#pcu-child-modal textarea:disabled{"
      output << "  background:#f1f5f9 !important;color:#64748b !important;"
      output << "  border-color:#e2e8f0 !important;cursor:not-allowed !important;}"
      # Field blocks
      output << ".pcu-field-block,.child-req-field{margin-bottom:0;}"
      # Textarea
      output << ".child-req-field textarea{"
      output << "  width:100%;padding:8px 10px;font-size:var(--pcu-fs);box-sizing:border-box;"
      output << "  border:1.5px solid #e2e8f0;border-radius:7px;height:auto;min-height:80px;"
      output << "  resize:vertical;font-family:inherit;transition:border-color 0.15s,box-shadow 0.15s;}"
      output << ".child-req-field textarea:focus{"
      output << "  outline:none;border-color:#3b82f6;box-shadow:0 0 0 3px rgba(59,130,246,0.12);}"
      # Badges
      output << ".pcu-badge{"
      output << "  display:inline-block;font-size:9px;font-weight:700;letter-spacing:0.04em;"
      output << "  border-radius:4px;padding:1px 5px;margin-left:5px;vertical-align:middle;"
      output << "  text-transform:uppercase;}"
      output << ".pcu-badge-std{background:#dbeafe;color:#1d4ed8;}"
      output << ".pcu-badge-req{background:#fee2e2;color:#b91c1c;}"
      output << ".pcu-badge-ro{background:#f1f5f9;color:#64748b;border:1px solid #cbd5e1;}"
      # jsToolBar — allow table picker and other dropdowns to overflow the modal
      output << "#pcu-child-modal .jstBlock{width:100%;box-sizing:border-box;overflow:visible;}"
      output << "#pcu-child-modal .jstEditor{width:100% !important;overflow:visible;}"
      output << "#pcu-child-modal .jstEditor textarea{height:80px;width:100% !important;box-sizing:border-box;"
      output << "  border:1.5px solid #e2e8f0;border-radius:7px;}"
      # Description / long-text boxes follow the popup font size; !important beats Redmine/theme textarea rules
      output << "#pcu-child-modal textarea{font-size:var(--pcu-fs) !important;font-family:inherit !important;line-height:1.5 !important;}"
      output << "#pcu-child-modal .jstPreview img,#pcu-child-modal .wiki-preview img{max-width:100%;height:auto;}"
      # jstoolbar toolbar row must allow its pickers to overflow
      output << "#pcu-child-modal .jstElements{overflow:visible;position:relative;}"
      # Pickers are portaled to body by JS — no modal-scoped CSS needed for them
      # Scrollable required-fields area stays visible so pickers escape
      output << "#pcu-required-fields{overflow:visible;}"
      # Spin-button removal
      output << "#pcu-child-modal input[type=number]{-moz-appearance:textfield;appearance:textfield;}"
      output << "#pcu-child-modal input[type=number]::-webkit-outer-spin-button,"
      output << "#pcu-child-modal input[type=number]::-webkit-inner-spin-button{-webkit-appearance:none;margin:0;}"
      # Snackbar — fixed at bottom-centre of viewport, visible without scrolling
      output << "#pcu-snackbar{position:fixed;bottom:32px;left:50%;transform:translateX(-50%) translateY(20px);"
      output << "  z-index:2147483646;min-width:280px;max-width:520px;padding:13px 22px;"
      output << "  border-radius:10px;font-size:14px;font-weight:600;text-align:center;"
      output << "  box-shadow:0 6px 24px rgba(0,0,0,0.18);pointer-events:none;"
      output << "  opacity:0;transition:opacity 0.25s,transform 0.25s;}"
      output << "#pcu-snackbar.pcu-snack-show{opacity:1;transform:translateX(-50%) translateY(0);}"
      # Files row
      output << ".pcu-files-row{margin-top:14px;padding:12px 0 0;border-top:1px solid #f1f5f9;}"
      output << ".pcu-files-row label{color:#374151;font-size:var(--pcu-fs-sm);font-weight:500;margin-bottom:6px;display:block;}"
      output << ".pcu-files-row input[type=file]{font-size:var(--pcu-fs-sm);color:#475569;}"
      # Footer — color from settings; buttons on the right
      output << ".pcu-modal-footer{"
      output << "  padding:14px 24px;border-top:2px solid #e2e8f0;"
      output << "  display:flex;gap:8px;flex-wrap:wrap;align-items:center;justify-content:flex-end;"
      output << "  background:linear-gradient(135deg,#{_fc1} 0%,#{_fc2} 100%);border-radius:0 0 12px 12px;}"
      # Buttons — base
      output << ".pcu-btn{"
      output << "  padding:8px 18px;font-size:var(--pcu-fs);border-radius:8px;cursor:pointer;border:none;"
      output << "  font-weight:600;font-family:inherit;letter-spacing:0.01em;"
      output << "  transition:all 0.15s;display:inline-flex;align-items:center;gap:6px;}"
      output << ".pcu-btn:active{transform:scale(0.97);}"
      # Save (primary green)
      output << ".pcu-btn-save{background:linear-gradient(135deg,#16a34a,#22c55e);color:#fff;"
      output << "  box-shadow:0 2px 8px rgba(34,197,94,0.3);}"
      output << ".pcu-btn-save:hover{background:linear-gradient(135deg,#15803d,#16a34a);"
      output << "  box-shadow:0 4px 12px rgba(34,197,94,0.4);}"
      # Save & Create Child (blue)
      output << ".pcu-btn-save-child{background:linear-gradient(135deg,#1d4ed8,#3b82f6);color:#fff;"
      output << "  box-shadow:0 2px 8px rgba(59,130,246,0.3);}"
      output << ".pcu-btn-save-child:hover{background:linear-gradient(135deg,#1e40af,#1d4ed8);"
      output << "  box-shadow:0 4px 12px rgba(59,130,246,0.4);}"
      # Clear (amber outline)
      output << ".pcu-btn-clear{background:#fff;color:#d97706;border:1.5px solid #fbbf24;"
      output << "  box-shadow:0 1px 4px rgba(217,119,6,0.15);}"
      output << ".pcu-btn-clear:hover{background:#fffbeb;border-color:#f59e0b;}"
      # Close (neutral)
      output << ".pcu-btn-close{background:#fff;color:#475569;border:1.5px solid #e2e8f0;"
      output << "  box-shadow:0 1px 4px rgba(0,0,0,0.06);}"
      output << ".pcu-btn-close:hover{background:#f1f5f9;border-color:#cbd5e1;}"
      output << ".pcu-btn:disabled{opacity:0.55;cursor:not-allowed;transform:none;}"
      # Subtask inject button
      output << ".pcu-subtask-btn{display:inline-flex;align-items:center;gap:4px;"
      output << "  background:none;color:#2563eb !important;border:none;"
      output << "  padding:0;font-size:0.85em;cursor:pointer;text-decoration:none !important;"
      output << "  margin-right:6px;vertical-align:middle;white-space:nowrap;font-weight:600;"
      output << "  letter-spacing:0.02em;}"
      output << ".pcu-subtask-btn:hover{color:#1d4ed8 !important;text-decoration:underline !important;}"
      # Greyed "Auto create tasks" button once every task exists
      output << ".pcu-subtask-btn.pcu-off,.pcu-subtask-btn.pcu-off:hover{color:#94a3b8 !important;"
      output << "  text-decoration:none !important;cursor:not-allowed;}"
      # Yes / No popup, centred in the window (built by pcuDialog)
      output << "#pcu-confirm{--pcu-fs:#{_base_fs}px;position:fixed;z-index:100000;left:0;top:0;width:100%;height:100%;"
      output << "  display:flex;align-items:center;justify-content:center;background:rgba(15,23,42,0.45);"
      output << "  font-family:'Inter',system-ui,-apple-system,sans-serif;animation:pcuFadeIn 0.15s ease;}"
      output << "#pcu-confirm .pcu-confirm-box{background:#fff;border-radius:12px;width:440px;max-width:92%;"
      output << "  box-shadow:0 20px 50px rgba(15,23,42,0.35);overflow:hidden;}"
      output << "#pcu-confirm .pcu-confirm-head{padding:14px 20px;font-size:15px;font-weight:700;color:#1e3a8a;"
      output << "  border-bottom:2px solid #e2e8f0;"
      output << "  background:linear-gradient(135deg,#{hdr_color1} 0%,#{hdr_color2} 100%);}"
      # Header with the robot logo, a thin divider and the title ("Auto Create Tasks" popup)
      output << "#pcu-confirm .pcu-confirm-head.pcu-head-logo{display:flex;align-items:center;gap:12px;"
      output << "  padding:8px 20px;font-size:16px;}"
      # Logo and divider in the popup headers (robot: Auto Create Tasks, clipboard: Create Child)
      output << "#pcu-confirm .pcu-head-logo-img,#pcu-child-modal .pcu-head-logo-img{display:block;flex:none;"
      output << "  width:46px;height:46px;max-width:none;margin:0;padding:0;border:0;background:none;"
      output << "  box-shadow:none;object-fit:contain;}"
      output << "#pcu-confirm .pcu-head-sep,#pcu-child-modal .pcu-head-sep{display:block;flex:none;width:2px;"
      output << "  height:28px;border-radius:1px;background:#94a3b8;}"
      output << "#pcu-confirm .pcu-confirm-msg{padding:18px 20px;font-size:14px;line-height:1.55;color:#334155;}"
      output << "#pcu-confirm .pcu-confirm-foot{padding:12px 20px;display:flex;justify-content:flex-end;gap:8px;"
      output << "  border-top:2px solid #e2e8f0;background:linear-gradient(135deg,#{_fc1} 0%,#{_fc2} 100%);}"
      # Task checkboxes in that popup (Redmine/theme label rules reset)
      output << "#pcu-confirm .pcu-dt-list{margin-top:12px;display:flex;flex-direction:column;gap:8px;}"
      output << "#pcu-confirm .pcu-dt-row{display:flex;align-items:center;gap:10px;float:none;width:auto;margin:0;"
      output << "  padding:9px 12px;border:1.5px solid #e2e8f0;border-radius:8px;cursor:pointer;text-align:left;"
      output << "  font-size:14px;font-weight:600;color:#1e293b;background:#fff;}"
      output << "#pcu-confirm .pcu-dt-row:hover{border-color:#93c5fd;background:#f8fafc;}"
      output << "#pcu-confirm .pcu-dt-row input{margin:0;width:16px;height:16px;cursor:pointer;accent-color:#16a34a;}"
      output << "#pcu-confirm .pcu-dt-row.pcu-dt-off{color:#94a3b8;cursor:not-allowed;background:#f8fafc;border-color:#e2e8f0;}"
      output << "#pcu-confirm .pcu-dt-row.pcu-dt-off input{cursor:not-allowed;}"
      output << "#pcu-confirm .pcu-dt-note{margin-left:auto;font-size:12.5px;font-weight:400;color:#94a3b8;}"
      output << "</style>"

      # Trackers that have children configured → show "Save & Create Child Tracker" button
      trackers_with_children = (Setting.plugin_redmine_parent_to_child_update['popup_child_trackers_by_parent'] || {})
                                 .select { |_, v| v.to_s.strip.present? }.keys.map(&:to_s)
      # Hardcoded parent tracker names — these always get "Save & Create Child Tracker" button
      popup_parent_names_set = %w[change\ request user\ story]
      # Current issue is itself a parent tracker → always show chain buttons
      current_is_parent = popup_parent_names_set.any? { |n| n.casecmp?(issue.tracker.name) }

      # JS map: tracker_id => { hasChildren, isTerminal }
      tracker_has_children_js = trackers.map { |t|
        is_terminal = !popup_parent_names_set.include?(t.name.downcase)
        "\"#{t.id}\":{c:#{trackers_with_children.include?(t.id.to_s)},term:#{is_terminal}}"
      }.join(',')
      # JS map: tracker_id => tracker_name (for display)
      tracker_names_js = trackers.map { |t|
        "\"#{t.id}\":#{t.name.to_json}"
      }.join(',')

      # ── Modal HTML (always rendered, hidden by default) ────────────────────
      output << "<div id='pcu-child-modal'>"
      output << "  <div class='pcu-modal-box'>"

      # Header: clipboard logo, a thin divider and the title on the left, X close button on the right.
      # The logo loads only when the popup opens; if it can't load, it and the divider are removed and
      # the header is the plain title, as it is without the logo.
      create_child_logo = pcu_plugin_image(hook_view, 'create_child_logo.webp',
        class: 'pcu-head-logo-img', loading: 'lazy',
        onerror: "var h=this.closest('.pcu-modal-header');if(h)h.classList.remove('pcu-head-logo');" \
                 "if(this.nextElementSibling)this.nextElementSibling.remove();this.remove();")
      if create_child_logo.present?
        output << "  <div class='pcu-modal-header pcu-head-logo'>"
        output << "    <div class='pcu-modal-title'>#{create_child_logo}<span class='pcu-head-sep'></span><h3>Create Child Tracker</h3></div>"
      else
        output << "  <div class='pcu-modal-header'>"
        output << "    <h3>Create Child Tracker</h3>"
      end
      output << "    <button type='button' class='pcu-modal-close-x' onclick='pcuCloseModal()' title='Close'>&#10005;</button>"
      output << "  </div>"

      # Body
      output << "  <div class='pcu-modal-body'>"
      output << "    <p class='pcu-desc'>Create a child tracker under <strong>#{safe_tracker_name} ##{issue.id} &ndash; #{safe_subject}</strong>.</p>"

      # Tracker type + Subject in a 2-column top row
      output << "    <div class='pcu-top-row'>"
      output << "      <div class='pcu-field-block'>"
      output << "        <label for='pcu-tracker-select'>Child tracker type <span style='color:red'>*</span></label>"
      output << "        <select id='pcu-tracker-select' onchange='pcuOnTrackerChange(#{issue.id})'>"
      trackers.each_with_index do |t, i|
        output << "          <option value='#{t.id}'#{i == 0 ? ' selected' : ''}>#{ERB::Util.html_escape(t.name)}</option>"
      end
      output << "        </select>"
      output << "      </div>"
      output << "      <div class='pcu-field-block'>"
      output << "        <label for='pcu-subject'>Tracker subject <span style='color:red'>*</span></label>"
      output << "        <input type='text' id='pcu-subject' value='#{safe_subject}' placeholder='Enter tracker subject'>"
      output << "      </div>"
      output << "    </div>"

      # Dynamic fields — rendered in 3-column grid by CSS; text/textarea fields span full width via JS
      output << "    <div id='pcu-required-fields'></div>"

      # File upload — full-width row below the fields grid
      max_size_kb = Setting.attachment_max_size.to_i rescue 5120
      max_size_mb = (max_size_kb / 1024.0).round(1)
      output << "    <div class='pcu-files-row'>"
      output << "      <label for='pcu-files' style='font-size:12px;font-weight:bold;margin-bottom:3px;display:block;'>Files</label>"
      output << "      <div style='display:flex;align-items:center;gap:12px;'>"
      output << "        <input type='file' id='pcu-files' multiple style='font-size:12px;' onchange='pcuAddFiles(this)'>"
      output << "        <span style='color:#888;font-size:11px;'>Max #{max_size_mb} MB per file. Choose files repeatedly to add from different folders.</span>"
      output << "      </div>"
      output << "      <div id='pcu-file-list' style='margin-top:6px;'></div>"
      output << "    </div>"

      output << "  </div>"

      # Footer buttons
      output << "  <div class='pcu-modal-footer'>"
      output << "    <button type='button' class='pcu-btn pcu-btn-save' id='pcu-btn-save'"
      output << "            onclick='pcuSubmit(#{issue.id},false)'>Save Tracker</button>"
      output << "    <button type='button' class='pcu-btn pcu-btn-save-child' id='pcu-btn-save-child'"
      output << "            onclick='pcuSubmit(#{issue.id},true)' style='display:none'>Save &amp; Create Child Tracker</button>"
      output << "    <button type='button' class='pcu-btn pcu-btn-clear'"
      output << "            onclick='pcuClearFields()'>Clear</button>"
      output << "    <button type='button' class='pcu-btn pcu-btn-close'"
      output << "            onclick='pcuCloseModal()'>Close</button>"
      output << "  </div>"
      output << "  </div>"
      output << "</div>"
      # Snackbar element — lives outside the modal so it's never clipped or scrolled away
      output << "<div id='pcu-snackbar'></div>"

      # ── JavaScript ────────────────────────────────────────────────────────
      output << "<script type='text/javascript'>"

      output << "var pcuTrackerInfo={#{tracker_has_children_js}};"
      output << "var pcuTrackerNames={#{tracker_names_js}};"

      # "Auto create Dev & Test tasks" checkbox popup: the tasks (ok: false = no Task Category
      # option for it) and the ones this issue already has, for the button state and the popup.
      # The popup also opens after "Save & Close" on a User Story whose tracker is enabled here.
      # The server checks everything again on use.
      dev_test_ids    = RedmineParentToChildUpdate.dev_test_tracker_ids
      dev_test_button = dev_test_ids.include?(issue.tracker_id.to_s)
      dev_test_popup  = dev_test_button || trackers.any? { |t| dev_test_ids.include?(t.id.to_s) }
      dev_test_state  = RedmineParentToChildUpdate::DevTest.default_page_state
      if dev_test_popup
        begin
          dev_test_state = RedmineParentToChildUpdate::DevTest.page_state(issue, dev_test_button)
        rescue => e
          Rails.logger.error("[PCU] Dev & Test lookup failed for ##{issue.id}: #{e.class}: #{e.message}")
        end
      end
      # Robot logo in that popup's header (assets/images); without it the popup shows just the title.
      auto_logo_html = ''
      auto_logo_html = pcu_plugin_image(hook_view, 'auto_create_tasks_logo.webp', class: 'pcu-head-logo-img') if dev_test_popup
      dev_test_parent = "#{issue.tracker.name} ##{issue.id}"
      output << "var pcuDevTestTasks=#{dev_test_state[:tasks].to_json};"
      output << "var pcuDevTestExisting=#{dev_test_state[:existing].to_json};"
      output << "var pcuDevTestParent=#{dev_test_parent.to_json};"
      output << "var pcuDevTestTrackerIds=#{dev_test_ids.to_json};"
      output << "var pcuDevTestField=#{RedmineParentToChildUpdate::DevTest::CATEGORY_FIELD.to_json};"
      output << "var pcuAutoLogo=#{auto_logo_html.to_json};"
      # Legacy alias — keeps any other code that references this working
      output << "var pcuTrackerHasChildren={};"
      output << "Object.keys(pcuTrackerInfo).forEach(function(k){pcuTrackerHasChildren[k]=pcuTrackerInfo[k].c;});"

      output << "function pcuCsrfToken(){"
      output << "  var m=document.querySelector('meta[name=csrf-token]');"
      output << "  if(m) return m.getAttribute('content');"
      output << "  var i=document.querySelector('input[name=authenticity_token]');"
      output << "  return i?i.value:null;"
      output << "}"

      # Close and fully reset the modal
      output << "function pcuCloseModal(){"
      output << "  document.getElementById('pcu-child-modal').style.display='none';"
      output << "  document.getElementById('pcu-required-fields').innerHTML='';"
      output << "  var msg=document.getElementById('pcu-snackbar');"
      output << "  if(msg){msg.classList.remove('pcu-snack-show');msg.textContent='';}"
      output << "  document.getElementById('pcu-btn-save').disabled=false;"
      output << "  var sc=document.getElementById('pcu-btn-save-child');"
      output << "  if(sc) sc.disabled=false;"
      output << "}"

      # Clear all editable fields in the popup (reset to blank / first option)
      output << "function pcuClearFields(){"
      output << "  document.getElementById('pcu-subject').value='';"
      output << "  document.querySelectorAll('#pcu-required-fields .pcu-req-cf').forEach(function(inp){"
      output << "    if(inp.tagName==='SELECT') inp.selectedIndex=0;"
      output << "    else inp.value='';"
      output << "  });"
      output << "  var fi=document.getElementById('pcu-files');"
      output << "  if(fi) fi.value='';"
      output << "  pcuSelectedFiles=[]; pcuRenderFiles();"
      output << "  var msg=document.getElementById('pcu-snackbar');"
      output << "  if(msg){msg.classList.remove('pcu-snack-show');msg.textContent='';}"
      output << "}"

      # Update buttons and load fields when tracker changes
      output << "function pcuOnTrackerChange(parentId){"
      output << "  var tid=document.getElementById('pcu-tracker-select').value;"
      output << "  var info=pcuTrackerInfo[tid]||{c:false,term:true};"
      output << "  var sc=document.getElementById('pcu-btn-save-child');"
      output << "  var saveBtn=document.getElementById('pcu-btn-save');"
      output << "  var closeBtn=document.getElementById('pcu-btn-close');"
      # Show "Save & Create Child" only when current issue is a parent tracker AND
      # the selected child tracker is also a chain parent (not terminal, e.g. User Story).
      # When Task is selected (terminal), hide the button.
      if current_is_parent
        output << "  var showChain=!info.term;"
        output << "  if(sc) sc.style.display=(showChain?'':'none');"
        output << "  if(saveBtn) saveBtn.textContent='Save Tracker';"
        output << "  if(closeBtn) closeBtn.textContent=(showChain?'Close':'Cancel');"
      else
        output << "  if(sc) sc.style.display='none';"
        output << "  if(saveBtn) saveBtn.textContent='Save';"
        output << "  if(closeBtn) closeBtn.textContent='Cancel';"
      end
      # Creating a User Story: the save button becomes "Save & Close" and the popup does not
      # reopen after the save (other child types keep reopening until the user closes it)
      output << "  var closeAfter=(pcuTrackerNames[tid]||'').trim().toLowerCase()==='user story';"
      output << "  if(saveBtn){ saveBtn.dataset.closeAfter=closeAfter?'1':''; if(closeAfter) saveBtn.textContent='Save & Close'; }"
      output << "  pcuLoadRequiredFields(parentId);"
      output << "}"

      # Searchable dropdown wrapper — replaces a <select> with a custom
      # search-input + dropdown list so users can type to filter options.
      # The original <select> is kept hidden so form submission still works.
      output << "function pcuMakeSearchable(sel){"
      output << "  if(!sel||sel.tagName!=='SELECT'||sel._pcuSearchable) return;"
      output << "  sel._pcuSearchable=true;"
      output << "  sel.style.display='none';"
      output << "  var wrap=document.createElement('div');"
      output << "  wrap.style.cssText='position:relative;width:100%;';"
      output << "  sel.parentNode.insertBefore(wrap,sel);"
      output << "  wrap.appendChild(sel);"
      output << "  var inp=document.createElement('input');"
      output << "  inp.type='text'; inp.autocomplete='off'; inp.placeholder='Search…';"
      output << "  inp.style.cssText='width:100%;padding:7px 28px 7px 10px;font-size:var(--pcu-fs);box-sizing:border-box;border:1.5px solid #e2e8f0;border-radius:7px;cursor:pointer;background:#fff url(\"data:image/svg+xml,%3Csvg xmlns=%27http://www.w3.org/2000/svg%27 width=%2712%27 height=%2212%27 viewBox=%270 0 12 12%27%3E%3Cpath d=%27M6 8L1 3h10z%27 fill=%27%2364748b%27/%3E%3C/svg%3E\") no-repeat right 8px center;';"
      output << "  wrap.appendChild(inp);"  # MUST add input to DOM before syncing label
      # Show selected label initially
      output << "  function pcuSyncLabel(){"
      output << "    var opt=sel.options[sel.selectedIndex];"
      output << "    inp.value=opt&&opt.value?opt.textContent:'';"
      output << "    inp.placeholder=opt&&opt.value?'':( sel.options[0]?sel.options[0].textContent:'-- Select --' );"
      output << "  } pcuSyncLabel();"
      output << "  var dd=document.createElement('div');"
      output << "  dd.style.cssText='display:none;position:fixed;background:#fff;border:1px solid #cbd5e1;border-radius:8px;box-shadow:0 4px 16px rgba(0,0,0,0.12);z-index:2147483640;min-width:200px;max-height:220px;overflow-y:auto;';"
      output << "  document.body.appendChild(dd);"
      output << "  function pcuBuildOpts(filter){"
      output << "    dd.innerHTML='';"
      output << "    var f=(filter||'').toLowerCase();"
      output << "    Array.from(sel.options).forEach(function(o){"
      output << "      if(f&&o.textContent.toLowerCase().indexOf(f)<0) return;"
      output << "      var li=document.createElement('div');"
      output << "      li.textContent=o.textContent;"
      output << "      li.style.cssText='padding:7px 12px;cursor:pointer;font-size:var(--pcu-fs);';"
      output << "      if(o.value===sel.value) li.style.background='#eff6ff';"
      output << "      li.addEventListener('mousedown',function(e){"
      output << "        e.preventDefault();"
      output << "        sel.value=o.value;"
      output << "        sel.dispatchEvent(new Event('change',{bubbles:true}));"
      output << "        pcuSyncLabel(); dd.style.display='none';"
      output << "      });"
      output << "      li.addEventListener('mouseover',function(){ li.style.background='#f1f5f9'; });"
      output << "      li.addEventListener('mouseout',function(){ li.style.background=o.value===sel.value?'#eff6ff':''; });"
      output << "      dd.appendChild(li);"
      output << "    });"
      output << "  }"
      output << "  function pcuOpenDd(){"
      output << "    if(sel.disabled) return;"
      output << "    pcuBuildOpts('');" # show all options on open
      output << "    var br=inp.getBoundingClientRect();"
      output << "    dd.style.top=(br.bottom+2)+'px'; dd.style.left=br.left+'px'; dd.style.width=br.width+'px';"
      output << "    dd.style.display='block';"
      output << "  }"
      output << "  inp.addEventListener('focus',function(){ inp.value=''; pcuOpenDd(); });"
      output << "  inp.addEventListener('input',function(){ pcuBuildOpts(inp.value); dd.style.display='block'; });"
      output << "  inp.addEventListener('blur',function(){ setTimeout(function(){ dd.style.display='none'; pcuSyncLabel(); },150); });"
      output << "  inp.addEventListener('click',function(){ if(dd.style.display==='none') pcuOpenDd(); });"
      # Sync disabled/background state from the hidden select
      output << "  var selObs=new MutationObserver(function(){"
      output << "    inp.disabled=sel.disabled;"
      output << "    inp.style.background=sel.disabled?'#f5f5f5 none':'#fff url(\"data:image/svg+xml,%3Csvg xmlns=%27http://www.w3.org/2000/svg%27 width=%2712%27 height=%2212%27 viewBox=%270 0 12 12%27%3E%3Cpath d=%27M6 8L1 3h10z%27 fill=%27%2364748b%27/%3E%3C/svg%3E\") no-repeat right 8px center';"
      output << "    inp.style.color=sel.disabled?'#888':'';"
      output << "    inp.style.cursor=sel.disabled?'not-allowed':'pointer';"
      output << "  });"
      output << "  selObs.observe(sel,{attributes:true,attributeFilter:['disabled']});"
      # Expose value getter so pcuSaveFieldValues/pcuRestoreFieldValues still work
      output << "  sel._pcuSearchWrap={ syncLabel:pcuSyncLabel };"
      output << "}"

      # Save current field values keyed by field id (std_key or cf_id or ext_key).
      output << "function pcuSaveFieldValues(){"
      output << "  var saved={};"
      output << "  document.querySelectorAll('#pcu-required-fields .pcu-req-cf').forEach(function(inp){"
      output << "    var key=inp.dataset.stdKey||('cf_'+inp.dataset.cfId)||('ext_'+inp.dataset.extKey)||'';"
      output << "    if(!key) return;"
      output << "    if(inp.dataset.fieldFormat==='multiselect'&&inp._msWrap){"
      output << "      saved[key]=Object.assign({},inp._msWrap._selected);"
      output << "    } else { saved[key]=inp.value; }"
      output << "  });"
      output << "  return saved;"
      output << "}"
      output << "function pcuRestoreFieldValues(saved){"
      output << "  if(!saved) return;"
      output << "  document.querySelectorAll('#pcu-required-fields .pcu-req-cf').forEach(function(inp){"
      output << "    var key=inp.dataset.stdKey||('cf_'+inp.dataset.cfId)||('ext_'+inp.dataset.extKey)||'';"
      output << "    if(!key||!(key in saved)) return;"
      output << "    if(inp.dataset.fieldFormat==='multiselect'&&inp._msWrap){"
      output << "      inp._msWrap._selected=saved[key]||{};"
      output << "      if(typeof msPills==='function') msPills();"
      output << "    } else if(saved[key]!==undefined&&saved[key]!==''){"
      output << "      inp.value=saved[key];"
      output << "      if(inp._pcuSearchWrap) inp._pcuSearchWrap.syncLabel();"
      output << "    }"
      output << "  });"
      output << "}"
      # Load admin-configured popup fields for selected tracker + current status
      output << "var _pcuFieldsAbort=null;"
      output << "function pcuLoadRequiredFields(parentId,statusId,savedValues){"
      output << "  if(_pcuFieldsAbort){try{_pcuFieldsAbort.abort();}catch(e){}}"
      output << "  _pcuFieldsAbort=new AbortController();"
      output << "  var _mySignal=_pcuFieldsAbort.signal;"
      output << "  var tid=document.getElementById('pcu-tracker-select').value;"
      output << "  var box=document.getElementById('pcu-required-fields');"
      output << "  if(!tid) return;"
      output << "  var url='/redmine_parent_to_child_update/child_issues/required_fields/'+parentId+'?tracker_id='+tid;"
      output << "  if(statusId) url+='&status_id='+statusId;"
      output << "  box.innerHTML='';"
      output << "  fetch(url,{"
      output << "    headers:{'X-Requested-With':'XMLHttpRequest','Accept':'application/json'},"
      output << "    credentials:'same-origin',"
      output << "    signal:_mySignal"
      output << "  }).then(function(r){"
      output << "    if(_mySignal.aborted) return Promise.reject({name:'AbortError'});"
      output << "    if(!r.ok) return r.json().then(function(j){throw new Error(j.error||('HTTP '+r.status));});"
      output << "    return r.json();"
      output << "  })"
      output << "  .then(function(json){"
      output << "    if(_mySignal.aborted) return;"
      output << "    if(json.error){ pcuShowStatus('Could not load fields: '+json.error,'#fef2f2','#991b1b'); return; }"
      output << "    if(!json.fields||json.fields.length===0) return;"
      output << "    json.fields.forEach(function(cf){"
      # text/textarea fields span all 3 columns; everything else fits in one column
      output << "      var isWide=(cf.field_format==='text');"
      output << "      var w=document.createElement('div');"
      output << "      w.className='child-req-field'+(isWide?' pcu-field-full':'');"
      output << "      var lb=document.createElement('label');"
      output << "      var badge=cf.is_readonly"
      output << "        ? '<span class=\"pcu-badge pcu-badge-ro\">read-only</span>'"
      output << "        : (cf.is_required"
      output << "          ? '<span class=\"pcu-badge pcu-badge-req\">required</span>'"
      output << "          : (cf.is_standard"
      output << "            ? '<span class=\"pcu-badge pcu-badge-std\">std</span>'"
      output << "            : ''));"
      output << "      lb.innerHTML=cf.name+badge; w.appendChild(lb);"
      output << "      var initVal=(cf.value&&cf.value.trim()!=='')?cf.value:(cf.default_value||'');"
      output << "      var inp;"
      # 'select' = standard fields with dynamic options (user, priority, category, version)
      output << "      if(cf.field_format==='select'&&cf.possible_values.length>0){"
      output << "        inp=document.createElement('select');"
      output << "        var bk=document.createElement('option'); bk.value=''; bk.textContent='-- Select --'; inp.appendChild(bk);"
      output << "        cf.possible_values.forEach(function(pv){"
      output << "          var o=document.createElement('option');"
      output << "          o.value=pv.value||pv; o.textContent=pv.label||pv;"
      output << "          if(o.value===initVal) o.selected=true; inp.appendChild(o);"
      output << "        });"
      # 'list' = custom fields with static options
      output << "      } else if(cf.field_format==='list'&&cf.possible_values.length>0){"
      output << "        inp=document.createElement('select');"
      output << "        var bk=document.createElement('option'); bk.value=''; bk.textContent='-- Select --'; inp.appendChild(bk);"
      output << "        cf.possible_values.forEach(function(v){"
      output << "          var o=document.createElement('option'); o.value=v; o.textContent=v;"
      output << "          if(v===initVal) o.selected=true; inp.appendChild(o);"
      output << "        });"
      output << "      } else if(cf.field_format==='bool'){"
      output << "        inp=document.createElement('select');"
      output << "        [['','-- Select --'],['0','No'],['1','Yes']].forEach(function(p){"
      output << "          var o=document.createElement('option'); o.value=p[0]; o.textContent=p[1];"
      output << "          if(p[0]===initVal) o.selected=true; inp.appendChild(o);"
      output << "        });"
      output << "      } else if(cf.field_format==='date'){"
      output << "        inp=document.createElement('input'); inp.type='date';"
      output << "        if(initVal) inp.value=initVal;"
      output << "      } else if(cf.field_format==='float'){"
      output << "        inp=document.createElement('input'); inp.type='number'; inp.step='0.01';"
      output << "        if(initVal) inp.value=initVal;"
      output << "      } else if(cf.field_format==='int'){"
      output << "        inp=document.createElement('input'); inp.type='number';"
      output << "        if(initVal) inp.value=initVal;"
      output << "      } else if(cf.is_standard&&cf.std_key==='parent_issue_id'){"
      output << "        inp=document.createElement('input'); inp.type='text';"
      output << "        inp.readOnly=true;"
      output << "        inp.style.cssText='width:100%;padding:7px 10px;font-size:var(--pcu-fs);box-sizing:border-box;height:auto;min-height:34px;background:#f8fafc;color:#475569;border:1.5px solid #e2e8f0;border-radius:7px;cursor:default;';"
      output << "        if(initVal) inp.value='#'+initVal;"
      output << "      } else if(cf.field_format==='text'){"
      output << "        inp=document.createElement('textarea'); inp.rows=3;"
      output << "        inp.style.cssText='width:100%;padding:8px 10px;box-sizing:border-box;min-height:80px;resize:vertical;';"
      output << "        if(cf.is_standard&&cf.std_key==='description') inp.id='pcu-desc-textarea';"
      output << "        if(initVal) inp.value=initVal;"
      output << "      } else if(cf.field_format==='color'){"
      output << "        inp=document.createElement('input'); inp.type='color';"
      output << "        inp.style.cssText='width:60px;height:32px;padding:2px;border:1.5px solid #e2e8f0;border-radius:7px;cursor:pointer;';"
      output << "        if(initVal) inp.value=initVal;"
      output << "      } else if(cf.field_format==='multiselect'&&cf.possible_values.length>0){"
      # Build a custom searchable multi-select widget; inp is a hidden sentinel div
      output << "        var msWrap=document.createElement('div');"
      output << "        msWrap.style.cssText='position:relative;width:100%;box-sizing:border-box;';"
      # Pill container + search input row
      output << "        var msBox=document.createElement('div');"
      output << "        msBox.style.cssText='display:flex;flex-wrap:wrap;gap:4px;align-items:center;min-height:36px;padding:4px 8px;border:1.5px solid #e2e8f0;border-radius:7px;cursor:text;background:#fff;box-sizing:border-box;width:100%;';"
      output << "        var msSearch=document.createElement('input'); msSearch.type='text';"
      output << "        msSearch.placeholder='Search...';"
      output << "        msSearch.style.cssText='border:none;outline:none;flex:1;min-width:80px;font-size:var(--pcu-fs);background:transparent;padding:2px 0;';"
      output << "        msBox.appendChild(msSearch);"
      # Dropdown list
      output << "        var msDrop=document.createElement('div');"
      output << "        msDrop.style.cssText='display:none;position:absolute;top:100%;left:0;right:0;max-height:200px;overflow-y:auto;border:1.5px solid #bfdbfe;border-radius:7px;background:#fff;z-index:9999;box-shadow:0 4px 16px rgba(0,0,0,0.13);margin-top:2px;';"
      # Store selected values in a JS object on the wrapper
      output << "        msWrap._selected={};"
      output << "        function msRender(){"
      output << "          var q=msSearch.value.toLowerCase();"
      output << "          msDrop.innerHTML='';"
      output << "          var shown=0;"
      output << "          cf.possible_values.forEach(function(pv){"
      output << "            var val=pv.value||pv; var lbl=pv.label||pv;"
      output << "            if(q&&lbl.toLowerCase().indexOf(q)<0) return;"
      output << "            var li=document.createElement('div');"
      output << "            var isSel=!!msWrap._selected[val];"
      output << "            li.style.cssText='padding:7px 12px;cursor:pointer;font-size:var(--pcu-fs);display:flex;align-items:center;gap:8px;'+(isSel?'background:#eff6ff;color:#1d4ed8;':'');"
      output << "            var chk=document.createElement('span'); chk.textContent=isSel?'✓':''; chk.style.cssText='width:14px;display:inline-block;font-size:12px;color:#1d4ed8;';"
      output << "            li.appendChild(chk); li.appendChild(document.createTextNode(lbl));"
      output << "            li.addEventListener('mousedown',function(e){ e.preventDefault();"
      output << "              if(msWrap._selected[val]){ delete msWrap._selected[val]; } else { msWrap._selected[val]=lbl; }"
      output << "              msPills(); msRender();"
      output << "            });"
      output << "            msDrop.appendChild(li); shown++;"
      output << "          });"
      output << "          if(!shown){ var ni=document.createElement('div'); ni.textContent='No results'; ni.style.cssText='padding:8px 12px;color:#999;font-size:var(--pcu-fs);'; msDrop.appendChild(ni); }"
      output << "        }"
      output << "        function msPills(){"
      output << "          Array.from(msBox.querySelectorAll('.ms-pill')).forEach(function(p){p.remove();});"
      output << "          Object.keys(msWrap._selected).forEach(function(val){"
      output << "            var pill=document.createElement('span'); pill.className='ms-pill';"
      output << "            pill.style.cssText='display:inline-flex;align-items:center;gap:4px;background:#dbeafe;color:#1d4ed8;border-radius:12px;padding:2px 8px;font-size:var(--pcu-fs-sm);white-space:nowrap;';"
      output << "            pill.textContent=msWrap._selected[val];"
      output << "            var x=document.createElement('span'); x.textContent='×'; x.style.cssText='cursor:pointer;font-size:14px;line-height:1;margin-left:2px;color:#1d4ed8;';"
      output << "            x.addEventListener('click',function(){ delete msWrap._selected[val]; msPills(); });"
      output << "            pill.appendChild(x); msBox.insertBefore(pill,msSearch);"
      output << "          });"
      output << "        }"
      output << "        msSearch.addEventListener('input',function(){ msDrop.style.display='block'; msRender(); });"
      output << "        msSearch.addEventListener('focus',function(){ msDrop.style.display='block'; msRender(); });"
      output << "        msSearch.addEventListener('blur',function(){ setTimeout(function(){msDrop.style.display='none';},150); });"
      output << "        msBox.addEventListener('click',function(){ msSearch.focus(); });"
      output << "        msWrap.appendChild(msBox); msWrap.appendChild(msDrop);"
      # inp is a sentinel div that carries dataset attributes and _selected reference
      output << "        inp=document.createElement('div');"
      output << "        inp.style.display='none';"
      output << "        inp._msWrap=msWrap;"
      output << "        w.appendChild(msWrap);"
      output << "      } else {"
      output << "        inp=document.createElement('input'); inp.type='text';"
      output << "        if(initVal) inp.value=initVal;"
      output << "      }"
      # Tag inputs: std_key, ext_key, or cf_id so pcuSubmit knows how to post them
      output << "      if(cf.is_standard){ inp.dataset.stdKey=cf.std_key; }"
      output << "      else if(cf.is_extra){ inp.dataset.extKey=cf.ext_key; }"
      output << "      else { inp.dataset.cfId=cf.id; }"
      output << "      inp.dataset.fieldName=cf.name;"
      output << "      inp.dataset.fieldFormat=cf.field_format||'';"
      output << "      inp.dataset.required=cf.is_required?'1':'0';"
      output << "      if(cf.is_readonly){"
      output << "        inp.disabled=true;"
      output << "        inp.style.background='#f5f5f5';inp.style.color='#888';inp.style.cursor='not-allowed';"
      output << "        inp.title='Read-only (workflow permission)';"
      output << "      }"
      output << "      if(inp.type==='number'){inp.addEventListener('wheel',function(e){e.preventDefault();},{passive:false});}"
      output << "      inp.className='pcu-req-cf'; w.appendChild(inp); box.appendChild(w);"
      output << "      if(inp.tagName==='SELECT') pcuMakeSearchable(inp);"
      output << "    });"
      # Initialise Redmine's wiki toolbar on the description textarea if available.
      # jsToolBar is already loaded on issue pages; we call it after a short delay so
      # the textarea is fully in the DOM before the toolbar wraps it.
      _preview_url = begin
        preview_issue_path(project_id: issue.project.identifier)
      rescue
        begin
          Rails.application.routes.url_helpers.preview_issue_path(
            project_id: issue.project.identifier
          )
        rescue
          _url_root = (Redmine::Utils.relative_url_root.to_s rescue '').chomp('/')
          _proj_id  = ERB::Util.url_encode(issue.project.identifier.to_s)
          "#{_url_root}/preview/issue?project_id=#{_proj_id}"
        end
      end
      output << "    setTimeout(function(){"
      output << "      var descTa=document.getElementById('pcu-desc-textarea');"
      output << "      if(!descTa||typeof jsToolBar==='undefined'||descTa.dataset.tbInit) return;"
      output << "      descTa.dataset.tbInit='1';"
      output << "      try{"
      output << "        var tb=new jsToolBar(descTa);"
      output << "        if(tb.setHelpLink) tb.setHelpLink('');"
      # Leave previewPath unset so jstoolbar does NOT fire its own XHR (which would race and blank the panel)
      output << "        tb.draw();"
      # MutationObserver watches only style attribute changes (NOT childList) so our own
      # innerHTML writes don't re-trigger the observer and cause an infinite fetch loop.
      output << "        setTimeout(function(){"
      output << "          var jstBlock=descTa.parentNode;"
      output << "          while(jstBlock&&!jstBlock.classList.contains('jstBlock')) jstBlock=jstBlock.parentNode;"
      output << "          if(!jstBlock) return;"
      output << "          var previewBox=jstBlock.querySelector('.jstPreview,.wiki-preview');"
      output << "          var _prevFetching=false;"
      output << "          new MutationObserver(function(mutations){"
      output << "            mutations.forEach(function(m){"
      output << "              var t=m.target;"
      # Detect jstPreview becoming visible (style attribute on the previewBox element itself)
      output << "              if(previewBox&&t===previewBox&&m.attributeName==='style'){"
      output << "                if(previewBox.style.display==='none') return;" # hidden — ignore
      output << "                if(_prevFetching) return; _prevFetching=true;"
      output << "                previewBox.innerHTML='<em style=\"color:#64748b\">Loading preview…</em>';"
      output << "                var text=descTa.value;"
      output << "                var token=(document.querySelector('meta[name=csrf-token]')||{}).content||'';"
      output << "                fetch('#{_preview_url}',{"
      output << "                  method:'POST',"
      output << "                  headers:{'Content-Type':'application/x-www-form-urlencoded','X-Requested-With':'XMLHttpRequest'},"
      output << "                  credentials:'same-origin',"
      output << "                  body:'text='+encodeURIComponent(text)+'&authenticity_token='+encodeURIComponent(token)+'&project_id=#{ERB::Util.url_encode(issue.project.identifier.to_s)}'"
      output << "                }).then(function(r){return r.text();})"
      output << "                  .then(function(html){"
      # Wrap in .wiki so Redmine's wiki stylesheet (headings, bold, lists, code) applies.
      # Built in an inert <template> so pasted-image srcs are swapped before the browser requests them.
      output << "                    var tpl=document.createElement('template');"
      output << "                    tpl.innerHTML='<div class=\"wiki\">'+( html||'<em style=\"color:#94a3b8\">(empty)</em>' )+'</div>';"
      output << "                    pcuShowPastedImages(tpl.content);"
      output << "                    previewBox.innerHTML=''; previewBox.appendChild(tpl.content);"
      output << "                    _prevFetching=false;"
      output << "                  })"
      output << "                  .catch(function(e){previewBox.innerHTML='<em style=\"color:#c62828\">Preview failed.</em>';_prevFetching=false;});"
      output << "                return;"
      output << "              }"
      output << "            });"
      # Watch only style attributes, no childList — prevents innerHTML writes from re-triggering
      output << "          }).observe(jstBlock,{attributes:true,attributeFilter:['style'],subtree:true});"
      # Table/colour picker portal: move every toolbar dropdown div to document.body
      # so no ancestor overflow can clip it. Works for both eagerly-created pickers
      # (present after draw()) and lazily-created ones (added on first click).
      output << "          var jstEls=jstBlock.querySelector('.jstElements');"
      output << "          if(jstEls){"
      output << "            function pcuPortalPicker(picker,btn){"
      output << "              if(picker._pcuPortaled) return; picker._pcuPortaled=true;"
      output << "              document.body.appendChild(picker);"
      # Set position/z-index individually — do NOT use cssText which wipes display:none
      output << "              picker.style.position='fixed';"
      output << "              picker.style.zIndex='2147483647';"
      output << "              picker.style.top='-9999px';" # park off-screen until positioned
      output << "              picker.style.left='-9999px';"
      output << "              function pcuPosPicker(){"
      output << "                var d=picker.style.display||window.getComputedStyle(picker).display;"
      output << "                if(d==='none') return;"
      output << "                var br=btn.getBoundingClientRect();"
      output << "                picker.style.top=(br.bottom+2)+'px';"
      output << "                picker.style.left=br.left+'px';"
      output << "              }"
      # Position immediately — picker may already be visible (lazy creation on first click)
      output << "              pcuPosPicker();"
      # Re-position whenever jstoolbar toggles it visible on subsequent clicks
      output << "              new MutationObserver(pcuPosPicker).observe(picker,{attributes:true,attributeFilter:['style']});"
      output << "            }"
      # Portal pickers already in the DOM right after draw()
      output << "            jstEls.querySelectorAll('span>div,span>table,a>div,a>table').forEach(function(p){ pcuPortalPicker(p,p.parentNode); });"
      # Watch for lazily-created pickers added on first toolbar button click
      output << "            new MutationObserver(function(muts){"
      output << "              muts.forEach(function(m){"
      output << "                m.addedNodes.forEach(function(n){"
      output << "                  if(n.nodeType!==1) return;"
      output << "                  var btn=n.parentNode;"
      output << "                  if(btn&&(btn.tagName==='SPAN'||btn.tagName==='A')&&jstEls.contains(btn)) pcuPortalPicker(n,btn);"
      output << "                });"
      output << "              });"
      output << "            }).observe(jstEls,{childList:true,subtree:true});"
      output << "          }"
      output << "        },300);"
      output << "      }catch(e){ console.error('[PCU] toolbar init',e); }"
      output << "    },80);"
      # Restore saved values after field rebuild (used when Status changes)
      output << "    if(savedValues) setTimeout(function(){ pcuRestoreFieldValues(savedValues); },120);"
      # Wire Status select: when user changes status, reload fields for that status
      output << "    var statusSel=document.querySelector('#pcu-required-fields select[data-std-key=\"status_id\"]');"
      output << "    if(statusSel&&!statusSel._pcuStatusWired){"
      output << "      statusSel._pcuStatusWired=true;"
      output << "      statusSel.addEventListener('change',function(){"
      output << "        var sv=pcuSaveFieldValues();"
      output << "        sv['status_id']=this.value;"
      output << "        pcuLoadRequiredFields(#{issue.id},this.value,sv);"
      output << "      });"
      output << "    }"
      output << "  }).catch(function(err){ if(err&&err.name==='AbortError') return; pcuShowStatus('Field load failed: '+err.message,'#fdecea','#c62828'); });"
      output << "}"

      # Submit: withChain=true → Save & Create Child Tracker; false → Save Tracker / Save & Close
      # (Save & Close is the label when the child is a User Story; see pcuOnTrackerChange)
      # Image paste into Description: keep the pasted files, insert an inline reference,
      # and send them as attachments on save (they are matched to the reference by filename).
      md_fmt = %w[markdown common_mark].include?(Setting.text_formatting.to_s)
      output << "var pcuSelectedFiles=[];"
      output << "function pcuAddFiles(input){"
      output << "  Array.prototype.forEach.call(input.files,function(f){"
      output << "    var dup=pcuSelectedFiles.some(function(x){return x.name===f.name&&x.size===f.size&&x.lastModified===f.lastModified;});"
      output << "    if(!dup) pcuSelectedFiles.push(f);"
      output << "  });"
      output << "  input.value='';"
      output << "  pcuRenderFiles();"
      output << "}"
      output << "function pcuRenderFiles(){"
      output << "  var box=document.getElementById('pcu-file-list'); if(!box) return;"
      output << "  box.innerHTML='';"
      output << "  pcuSelectedFiles.forEach(function(f,idx){"
      output << "    var row=document.createElement('div');"
      output << "    row.style.cssText='display:flex;align-items:center;gap:8px;padding:3px 8px;margin-bottom:3px;background:#f8fafc;border:1px solid #e2e8f0;border-radius:5px;font-size:12px;';"
      output << "    var nm=document.createElement('span'); nm.style.cssText='flex:1;overflow:hidden;text-overflow:ellipsis;white-space:nowrap;';"
      output << "    nm.textContent=f.name+' ('+(f.size/1024).toFixed(1)+' KB)'; row.appendChild(nm);"
      output << "    var rm=document.createElement('button'); rm.type='button'; rm.textContent='Remove';"
      output << "    rm.style.cssText='border:none;background:#fee2e2;color:#b91c1c;border-radius:4px;padding:2px 8px;font-size:11px;cursor:pointer;';"
      output << "    rm.addEventListener('click',function(){ pcuSelectedFiles.splice(idx,1); pcuRenderFiles(); });"
      output << "    row.appendChild(rm); box.appendChild(row);"
      output << "  });"
      output << "}"
      output << "var pcuPastedFiles=[];"
      # Pasted images are uploaded only on save, so the preview shows them from a local blob URL
      output << "var pcuPastedUrls={};"
      output << "function pcuShowPastedImages(root){"
      output << "  root.querySelectorAll('img').forEach(function(img){"
      output << "    var src=(img.getAttribute('src')||'').split('?')[0];"
      output << "    var name=src.substring(src.lastIndexOf('/')+1);"
      output << "    try{ name=decodeURIComponent(name); }catch(e){}"
      output << "    if(pcuPastedUrls[name]) img.setAttribute('src',pcuPastedUrls[name]);"
      output << "  });"
      output << "}"
      output << "document.addEventListener('paste',function(e){"
      output << "  var ta=e.target;"
      output << "  if(!ta||ta.id!=='pcu-desc-textarea') return;"
      output << "  var items=(e.clipboardData&&e.clipboardData.items)||[];"
      output << "  var added=false;"
      output << "  for(var i=0;i<items.length;i++){"
      output << "    if(items[i].kind!=='file'||items[i].type.indexOf('image/')!==0) continue;"
      output << "    var blob=items[i].getAsFile(); if(!blob) continue;"
      output << "    var ext=(items[i].type.split('/')[1]||'png').replace('jpeg','jpg').replace(/[^a-z0-9]/gi,'');"
      output << "    var name='image-'+Date.now()+'-'+pcuPastedFiles.length+'.'+ext;"
      output << "    var pf=new File([blob],name,{type:blob.type});"
      output << "    pcuPastedFiles.push(pf);"
      output << "    pcuPastedUrls[name]=URL.createObjectURL(pf);"
      output << "    var ref=#{md_fmt ? "'!['+name+']('+name+')'" : "'!'+name+'!'"};"
      output << "    var s=ta.selectionStart,en=ta.selectionEnd;"
      output << "    ta.value=ta.value.substring(0,s)+ref+'\\n'+ta.value.substring(en);"
      output << "    ta.selectionStart=ta.selectionEnd=s+ref.length+1;"
      output << "    added=true;"
      output << "  }"
      output << "  if(added) e.preventDefault();"
      output << "});"
      output << "function pcuSubmit(parentId,withChain){"
      output << "  var tracker=document.getElementById('pcu-tracker-select').value;"
      output << "  var subject=document.getElementById('pcu-subject').value.trim();"
      output << "  if(!tracker){alert('Please select a child tracker type.');return;}"
      output << "  if(!subject){alert('Please enter a tracker subject.');return;}"
      output << "  var cfInputs=document.querySelectorAll('#pcu-required-fields .pcu-req-cf');"
      output << "  for(var i=0;i<cfInputs.length;i++){"
      output << "    if(cfInputs[i].disabled) continue;"
      output << "    if(cfInputs[i].dataset.required!=='1') continue;"
      output << "    if(!cfInputs[i].value||cfInputs[i].value.trim()===''){"
      output << "      var fn=cfInputs[i].dataset.fieldName||'A required field';"
      output << "      alert(fn+' cannot be blank.'); cfInputs[i].focus(); return;"
      output << "    }"
      output << "  }"
      output << "  var token=pcuCsrfToken();"
      output << "  if(!token){alert('CSRF token not found. Please reload.');return;}"
      output << "  var saveBtn=document.getElementById('pcu-btn-save');"
      output << "  var saveChildBtn=document.getElementById('pcu-btn-save-child');"
      output << "  saveBtn.disabled=true;"
      output << "  if(saveChildBtn) saveChildBtn.disabled=true;"
      output << "  var data=new FormData();"
      output << "  data.append('tracker_id',tracker);"
      output << "  data.append('subject',subject);"
      output << "  data.append('skip_chain',withChain?'0':'1');"
      # "Save & Close": ask the server not to reopen the popup after the reload
      output << "  var closeAfter=!withChain&&saveBtn.dataset.closeAfter==='1';"
      output << "  if(closeAfter) data.append('close_popup','1');"
      output << "  pcuSelectedFiles.forEach(function(f,fi){"
      output << "    data.append('attachments['+fi+'][file]',f);"
      output << "    data.append('attachments['+fi+'][filename]',f.name);"
      output << "  });"
      output << "  var descTaSub=document.getElementById('pcu-desc-textarea');"
      output << "  var attIdx=pcuSelectedFiles.length;"
      output << "  pcuPastedFiles.forEach(function(pf){"
      output << "    if(!descTaSub||descTaSub.value.indexOf(pf.name)<0) return;"
      output << "    data.append('attachments['+attIdx+'][file]',pf);"
      output << "    data.append('attachments['+attIdx+'][filename]',pf.name);"
      output << "    attIdx++;"
      output << "  });"
      output << "  cfInputs.forEach(function(inp){"
      output << "    if(inp.disabled) return;"
      output << "    if(inp.dataset.stdKey&&inp.value){"
      output << "      data.append('std_fields['+inp.dataset.stdKey+']',inp.value);"
      output << "    } else if(inp.dataset.extKey){"
      output << "      if(inp.dataset.fieldFormat==='multiselect'&&inp._msWrap){"
      output << "        Object.keys(inp._msWrap._selected).forEach(function(val){"
      output << "          data.append('ext_fields['+inp.dataset.extKey+'][]',val);"
      output << "        });"
      output << "      } else if(inp.value){ data.append('ext_fields['+inp.dataset.extKey+']',inp.value); }"
      output << "    } else if(inp.dataset.cfId&&inp.value){"
      output << "      data.append('custom_field_values['+inp.dataset.cfId+']',inp.value);"
      output << "    }"
      output << "  });"
      output << "  fetch('/redmine_parent_to_child_update/child_issues/create/'+parentId,{"
      output << "    method:'POST',"
      output << "    headers:{'X-CSRF-Token':token,'X-Requested-With':'XMLHttpRequest','Accept':'application/json'},"
      output << "    body:data,credentials:'same-origin'"
      output << "  }).then(function(r){"
      output << "    return r.text().then(function(t){"
      output << "      if(!r.ok){try{var j=JSON.parse(t);throw new Error(j.error||t);}catch(e){throw new Error(t);}}"
      output << "      return JSON.parse(t);"
      output << "    });"
      output << "  }).then(function(json){"
      output << "    if(json.error){"
      output << "      pcuShowStatus(json.error,'#fdecea','#c62828');"
      output << "      saveBtn.disabled=false;"
      output << "      if(saveChildBtn) saveChildBtn.disabled=false;"
      output << "    } else if(json.redirect_to){"
      output << "      pcuShowStatus('Tracker created! Loading child creation...','#f0fdf4','#166534');"
      output << "      setTimeout(function(){"
      output << "        pcuClearBeforeUnload();"
      output << "        window.location.href=json.redirect_to;"
      output << "      },500);"
      output << "    } else if(closeAfter&&pcuDevTestTrackerIds.indexOf(String(tracker))!==-1&&json.children&&json.children[0]){"
      # "Save & Close" on a User Story: offer the A&D / Development / Testing tasks for it.
      # No, Esc or an error closed with ✕ → reload as before.
      output << "      document.getElementById('pcu-child-modal').style.display='none';"
      output << "      pcuShowStatus('Tracker created successfully!','#f0fdf4','#166534');"
      output << "      var newId=json.children[0].id;"
      output << "      var pcuReload=function(){ pcuClearBeforeUnload(); window.location.reload(); };"
      output << "      pcuDevTestChoose((pcuTrackerNames[tracker]||'Tracker')+' #'+newId,{},"
      output << "        function(sel){ pcuAutoDevTest(newId,null,sel,pcuReload); },pcuReload);"
      output << "    } else {"
      output << "      if(closeAfter) document.getElementById('pcu-child-modal').style.display='none';"
      output << "      pcuShowStatus('Tracker created successfully!','#f0fdf4','#166534');"
      output << "      setTimeout(function(){"
      output << "        pcuClearBeforeUnload();"
      output << "        window.location.reload();"
      output << "      },1200);"
      output << "    }"
      output << "  }).catch(function(err){"
      output << "    pcuShowStatus(err.message,'#fef2f2','#991b1b');"
      output << "    saveBtn.disabled=false;"
      output << "    if(saveChildBtn) saveChildBtn.disabled=false;"
      output << "  });"
      output << "}"

      # Strip all beforeunload handlers so Redmine's file-attachment warning
      # does not block navigation after a successful save.
      output << "function pcuClearBeforeUnload(){"
      output << "  try{ window.onbeforeunload=null; }catch(e){}"
      output << "  try{ if(window.jQuery){ jQuery(window).off('beforeunload'); jQuery(document).off('beforeunload'); } }catch(e){}"
      # Redmine sometimes uses a custom event store — nuke the whole handlers list
      output << "  try{ if(window.jQuery&&jQuery._data){ var d=jQuery._data(window,'events')||{}; delete d.beforeunload; } }catch(e){}"
      output << "}"
      output << "var _pcuSnackTimer=null;"
      output << "function pcuShowStatus(msg,bg,color,border){"
      output << "  var el=document.getElementById('pcu-snackbar');"
      output << "  if(!el) return;"
      output << "  el.textContent=msg;"
      output << "  el.style.background=bg; el.style.color=color;"
      output << "  el.style.border='1.5px solid '+(border||(color==='#166534'?'#86efac':'#fca5a5'));"
      output << "  el.classList.add('pcu-snack-show');"
      output << "  if(_pcuSnackTimer) clearTimeout(_pcuSnackTimer);"
      # Auto-hide after 4 s (for error/info messages; success redirects before timeout)
      output << "  _pcuSnackTimer=setTimeout(function(){el.classList.remove('pcu-snack-show');},4000);"
      output << "}"

      # Error alert that stays until the user clicks its close (✕) button; onClose (optional) runs then
      output << "function pcuShowStickyAlert(msg,onClose){"
      output << "  var el=document.getElementById('pcu-sticky-alert');"
      output << "  if(!el){"
      output << "    el=document.createElement('div'); el.id='pcu-sticky-alert';"
      output << "    el.style.cssText='position:fixed;bottom:32px;left:50%;transform:translateX(-50%);z-index:2147483647;display:flex;align-items:flex-start;gap:12px;min-width:300px;max-width:560px;padding:13px 14px 13px 20px;border-radius:10px;background:#fef2f2;color:#991b1b;border:1.5px solid #fca5a5;font-size:14px;font-weight:600;line-height:1.45;box-shadow:0 6px 24px rgba(0,0,0,0.18);';"
      output << "    var txt=document.createElement('span'); txt.style.flex='1'; el.appendChild(txt);"
      output << "    var x=document.createElement('button'); x.type='button'; x.title='Close'; x.textContent='✕';"
      output << "    x.style.cssText='border:none;background:none;color:#991b1b;font-size:16px;line-height:1;cursor:pointer;padding:2px 4px;';"
      output << "    x.addEventListener('click',function(){ var cb=el._pcuOnClose; el.remove(); if(cb) cb(); });"
      output << "    el.appendChild(x); document.body.appendChild(el);"
      output << "  }"
      output << "  el._pcuOnClose=onClose||null;"
      output << "  el.firstChild.textContent=msg;"
      output << "}"

      # 'a', 'a and b', 'a, b and c'
      output << "function pcuJoin(a){ return a.length<2?a.join(''):a.slice(0,-1).join(', ')+' and '+a[a.length-1]; }"

      # Yes / No popup centred in the window. content is text or a DOM node. onYes runs on Yes;
      # onNo (optional) on No, Esc or a click outside the box. logo (optional) is an <img> tag shown
      # before the title behind a thin divider; both go if the image fails to load.
      # Returns the Yes button.
      output << "function pcuDialog(title,content,onYes,onNo,logo){"
      output << "  var old=document.getElementById('pcu-confirm'); if(old) old.remove();"
      output << "  var ov=document.createElement('div'); ov.id='pcu-confirm';"
      output << "  ov.setAttribute('role','dialog'); ov.setAttribute('aria-modal','true');"
      output << "  var box=document.createElement('div'); box.className='pcu-confirm-box';"
      output << "  var head=document.createElement('div'); head.className='pcu-confirm-head';"
      output << "  if(logo){"
      output << "    head.className+=' pcu-head-logo'; head.innerHTML=logo;"
      output << "    var sep=document.createElement('span'); sep.className='pcu-head-sep'; head.appendChild(sep);"
      output << "    var ht=document.createElement('span'); ht.textContent=title; head.appendChild(ht);"
      output << "    var im=head.querySelector('img');"
      output << "    if(im) im.addEventListener('error',function(){ head.classList.remove('pcu-head-logo'); im.remove(); sep.remove(); });"
      output << "  } else { head.textContent=title; }"
      output << "  var body=document.createElement('div'); body.className='pcu-confirm-msg';"
      output << "  if(typeof content==='string') body.textContent=content; else body.appendChild(content);"
      output << "  var foot=document.createElement('div'); foot.className='pcu-confirm-foot';"
      output << "  var no=document.createElement('button'); no.type='button'; no.className='pcu-btn pcu-btn-close'; no.textContent='No';"
      output << "  var yes=document.createElement('button'); yes.type='button'; yes.className='pcu-btn pcu-btn-save'; yes.textContent='Yes';"
      output << "  foot.appendChild(no); foot.appendChild(yes);"
      output << "  box.appendChild(head); box.appendChild(body); box.appendChild(foot); ov.appendChild(box);"
      output << "  function onKey(e){ if(e.key==='Escape'||e.keyCode===27){ e.preventDefault(); cancel(); } }"
      output << "  function close(){ document.removeEventListener('keydown',onKey,true); ov.remove(); }"
      output << "  function cancel(){ close(); if(onNo) onNo(); }"
      output << "  no.addEventListener('click',cancel);"
      output << "  ov.addEventListener('click',function(e){ if(e.target===ov) cancel(); });"
      output << "  yes.addEventListener('click',function(){ if(yes.disabled) return; close(); onYes(); });"
      output << "  document.addEventListener('keydown',onKey,true);"
      output << "  document.body.appendChild(ov);"
      output << "  return yes;"
      output << "}"

      # Tasks this issue doesn't have yet
      output << "function pcuDevTestMissing(){"
      output << "  return pcuDevTestTasks.filter(function(t){ return !pcuDevTestExisting[t.c]; });"
      output << "}"
      # 'Development Task #97678 and Testing Task #97679' for the ones it already has
      output << "function pcuDevTestExistingNames(){"
      output << "  return pcuJoin(pcuDevTestTasks.filter(function(t){ return pcuDevTestExisting[t.c]; })"
      output << "    .map(function(t){ return t.n+' #'+pcuDevTestExisting[t.c]; }));"
      output << "}"
      # Greys the button out once every task exists
      output << "function pcuDevTestRefresh(btn){"
      output << "  var done=pcuDevTestMissing().length===0;"
      output << "  btn.classList.toggle('pcu-off',done);"
      output << "  btn.setAttribute('aria-disabled',done?'true':'false');"
      output << "  btn.title=done?pcuDevTestExistingNames()+' already exist.'"
      output << "               :'Choose which of '+pcuJoin(pcuDevTestTasks.map(function(t){ return t.n; }))+' to create';"
      output << "}"
      # Checkbox popup: one row per task. A task the parent already has, or that has no
      # Task Category option, is shown greyed out. Yes stays disabled until a box is ticked;
      # onYes gets the ticked Task Category values.
      output << "function pcuDevTestChoose(parentLabel,existing,onYes,onNo){"
      output << "  var wrap=document.createElement('div');"
      output << "  var q=document.createElement('div'); q.textContent='Proceed to create the selected tasks under '+parentLabel+'?';"
      output << "  var list=document.createElement('div'); list.className='pcu-dt-list';"
      output << "  var boxes=[];"
      output << "  pcuDevTestTasks.forEach(function(t){"
      output << "    var row=document.createElement('label'); row.className='pcu-dt-row';"
      output << "    var cb=document.createElement('input'); cb.type='checkbox'; cb.value=t.c;"
      output << "    var name=document.createElement('span'); name.textContent=t.n;"
      output << "    row.appendChild(cb); row.appendChild(name);"
      output << "    var note=existing[t.c]?'already exists (#'+existing[t.c]+')':(t.ok?'':'no '+t.c+' option in '+pcuDevTestField);"
      output << "    if(note){"
      output << "      cb.disabled=true; row.classList.add('pcu-dt-off');"
      output << "      var s=document.createElement('span'); s.className='pcu-dt-note'; s.textContent=note; row.appendChild(s);"
      output << "    } else { boxes.push(cb); }"
      output << "    list.appendChild(row);"
      output << "  });"
      output << "  wrap.appendChild(q); wrap.appendChild(list);"
      output << "  var yes=pcuDialog('Auto Create Tasks',wrap,function(){"
      output << "    onYes(boxes.filter(function(b){ return b.checked; }).map(function(b){ return b.value; }));"
      output << "  },onNo,pcuAutoLogo);"
      output << "  function sync(){ yes.disabled=!boxes.some(function(b){ return b.checked; }); }"
      output << "  boxes.forEach(function(b){ b.addEventListener('change',sync); });"
      output << "  sync();"
      output << "  if(boxes[0]) boxes[0].focus();"
      output << "}"
      # Button click: explain if every task exists, otherwise open the checkbox popup
      output << "function pcuDevTestClick(parentId,btn){"
      output << "  if(btn.dataset.busy) return;"
      output << "  if(!pcuDevTestMissing().length){"
      output << "    pcuShowStatus(pcuDevTestExistingNames()+' already exist for '+pcuDevTestParent+'.','#eff6ff','#1e40af','#93c5fd');"
      output << "    return;"
      output << "  }"
      output << "  pcuDevTestChoose(pcuDevTestParent,pcuDevTestExisting,function(sel){ pcuAutoDevTest(parentId,btn,sel); });"
      output << "}"

      # Creates the ticked tasks (Task Category values in selected) under parentId, then reloads.
      # btn is the Subtasks button of this page's issue, or null after "Save & Close" on a new
      # User Story; afterError (optional) runs when the user closes the error alert.
      output << "function pcuAutoDevTest(parentId,btn,selected,afterError){"
      output << "  if(btn&&btn.dataset.busy) return;"
      output << "  var token=pcuCsrfToken();"
      output << "  if(!token){ pcuShowStickyAlert('Security token not found. Please reload the page.',afterError); return; }"
      output << "  var old=document.getElementById('pcu-sticky-alert'); if(old) old.remove();"
      output << "  var label=btn?btn.textContent:'';"
      output << "  if(btn){"
      output << "    btn.dataset.busy='1'; btn.textContent='CREATING TASKS...';"
      output << "    btn.style.pointerEvents='none'; btn.style.opacity='0.6';"
      output << "  } else { pcuShowStatus('Creating tasks...','#eff6ff','#1e40af','#93c5fd'); }"
      output << "  var body=new FormData();"
      output << "  selected.forEach(function(c){ body.append('tasks[]',c); });"
      output << "  fetch('/redmine_parent_to_child_update/child_issues/auto_dev_test/'+parentId,{"
      output << "    method:'POST',"
      output << "    headers:{'X-CSRF-Token':token,'X-Requested-With':'XMLHttpRequest','Accept':'application/json'},"
      output << "    body:body,credentials:'same-origin'"
      output << "  }).then(function(r){"
      output << "    return r.text().then(function(t){"
      output << "      var j=null; try{ j=JSON.parse(t); }catch(e){}"
      output << "      if(r.ok&&j&&!j.error) return j;"
      output << "      var err=new Error((j&&j.error)||(r.status===403"
      output << "        ?'You are not allowed to create subtasks in this project.'"
      output << "        :'No tasks were created (server error '+r.status+').'));"
      # The server's own list of tasks that already exist (e.g. created from another tab)
      output << "      if(j&&j.existing) err.existing=j.existing;"
      output << "      throw err;"
      output << "    });"
      output << "  }).then(function(json){"
      # busy stays set, so the button can't be clicked again before the reload
      output << "    pcuShowStatus(json.message||'Tasks created.','#f0fdf4','#166534');"
      output << "    setTimeout(function(){ pcuClearBeforeUnload(); window.location.reload(); },1200);"
      output << "  }).catch(function(err){"
      output << "    pcuShowStickyAlert(err.message,afterError);"
      output << "    if(!btn) return;"
      output << "    if(err.existing) pcuDevTestExisting=err.existing;"
      output << "    delete btn.dataset.busy; btn.textContent=label;"
      output << "    btn.style.pointerEvents=''; btn.style.opacity='';"
      output << "    pcuDevTestRefresh(btn);"
      output << "  });"
      output << "}"

      # Inject ➕ Create Child button immediately before Redmine's + ADD subtask link
      output << "function pcuInjectSubtaskButton(issueId){"
      output << "  if(document.getElementById('pcu-add-btn-'+issueId)) return;"
      # Find Redmine's native subtask "+ ADD" anchor — href contains parent_issue_id=<id>
      output << "  var addLink=null;"
      output << "  var anchors=document.querySelectorAll('a');"
      output << "  for(var i=0;i<anchors.length;i++){"
      output << "    var h=anchors[i].href||'';"
      output << "    if((h.indexOf('parent_issue_id='+issueId)!==-1||"
      output << "        h.indexOf('parent_issue_id%5D='+issueId)!==-1||"
      output << "        h.indexOf('%5Bparent_issue_id%5D='+issueId)!==-1)&&"
      output << "       (anchors[i].className.indexOf('icon-add')!==-1||"
      output << "        /\\/issues\\/new/i.test(h))){"
      output << "      addLink=anchors[i]; break;"
      output << "    }"
      output << "  }"
      # Fallback: find icon-add anchor near a subtask table
      output << "  if(!addLink){"
      output << "    var tbl=document.getElementById('issue_tree')||document.querySelector('table.issues.subtasks');"
      output << "    if(tbl){"
      output << "      var lk=tbl.querySelector('a.icon-add')||tbl.previousElementSibling&&tbl.previousElementSibling.querySelector('a.icon-add');"
      output << "      if(lk) addLink=lk;"
      output << "    }"
      output << "  }"
      output << "  if(!addLink) return;"
      output << "  var btn=document.createElement('a');"
      output << "  btn.id='pcu-add-btn-'+issueId;"
      output << "  btn.href='#';"
      output << "  btn.className='pcu-subtask-btn';"
      output << "  btn.title='Create child issue via popup';"
      output << "  btn.innerHTML='CREATE CHILD';"
      output << "  btn.addEventListener('click',function(e){"
      output << "    e.preventDefault();"
      output << "    pcuCloseModal();"
      output << "    document.getElementById('pcu-child-modal').style.display='block';"
      output << "    pcuOnTrackerChange(issueId);"
      output << "  });"
      output << "  addLink.parentNode.insertBefore(btn,addLink);
      addLink.style.display='none';"
      if dev_test_button
        output << "  var dt=document.createElement('a');"
        output << "  dt.id='pcu-devtest-btn-'+issueId;"
        output << "  dt.href='#';"
        output << "  dt.className='pcu-subtask-btn';"
        output << "  dt.textContent='AUTO CREATE TASKS';"
        output << "  dt.addEventListener('click',function(e){ e.preventDefault(); pcuDevTestClick(issueId,dt); });"
        output << "  btn.parentNode.insertBefore(dt,btn);"
        output << "  pcuDevTestRefresh(dt);"
      end
      # Make the parent container always visible (Redmine hides it until hover)
      output << "  var container=addLink.parentNode;"
      output << "  while(container&&container!==document.body){"
      output << "    var cs=window.getComputedStyle(container);"
      output << "    if(cs.display==='none'||cs.visibility==='hidden'||cs.opacity==='0'){"
      output << "      container.style.cssText+='display:block!important;visibility:visible!important;opacity:1!important;';"
      output << "    }"
      output << "    if(container.className&&(container.className.indexOf('contextual')!==-1||container.className.indexOf('links')!==-1)) {"
      output << "      container.style.cssText+='display:block!important;visibility:visible!important;opacity:1!important;';"
      output << "      break;"
      output << "    }"
      output << "    container=container.parentNode;"
      output << "  }"
      output << "}"

      # Move modal to <body> and auto-open for CR flow.
      # Use readyState check instead of just DOMContentLoaded: with Turbolinks/Hotwire
      # navigation DOMContentLoaded may already have fired when this inline script runs,
      # so the listener would never be called. Calling immediately when readyState is
      # already 'interactive' or 'complete' handles both cases.
      output << "(function(){"
      output << "  function pcuInitModal(){"
      output << "    var modal=document.getElementById('pcu-child-modal');"
      output << "    if(!modal) return;"
      output << "    if(modal.parentNode!==document.body) document.body.appendChild(modal);"
      if auto_open
        output << "    modal.style.display='block';"
        output << "    pcuOnTrackerChange(#{issue.id});"
      end
      output << "    pcuInjectSubtaskButton(#{issue.id});"
      output << "  }"
      output << "  if(document.readyState==='loading'){"
      output << "    document.addEventListener('DOMContentLoaded',pcuInitModal);"
      output << "  } else { pcuInitModal(); }"
      output << "})();"

      output << "</script>"
      output.html_safe
    end

    # ─── 4. EVERY PAGE: PROJECT TREES WITH CHECKBOXES ─────────────────────────
    # Wherever Redmine lists projects as a tree of checkboxes (the "Projects" box of custom fields
    # and trackers, the projects of "For any event on the selected projects only" in email
    # notifications, ...), ticking a project ticks all of its subprojects and unticking it unticks
    # them. Subprojects can still be changed one by one afterwards; disabled boxes are left alone.
    # Those trees all come from Redmine's render_project_nested_lists
    # (ul.projects > li > div with the project's checkbox, then the subprojects' ul). The listener
    # sits on the document, so trees in dialogs loaded later work too. Off when the plugin is
    # disabled in its settings.
    def view_layouts_base_html_head(context = {})
      settings = Setting.plugin_redmine_parent_to_child_update rescue nil
      return '' if settings && settings['enabled'] == '0'

      <<~'HTML'.html_safe
        <script>
        (function(){
          if (window.pcuProjectTreeCascade) return;
          window.pcuProjectTreeCascade = true;
          document.addEventListener('change', function(e){
            var box = e.target;
            if (!box || box.type !== 'checkbox' || !box.closest) return;
            var li = box.closest('ul.projects li');
            if (!li || !li.firstElementChild || !li.firstElementChild.contains(box)) return;
            for (var i = 0; i < li.children.length; i++) {
              if (li.children[i].tagName !== 'UL') continue;
              var subs = li.children[i].querySelectorAll('input[type=checkbox]');
              for (var j = 0; j < subs.length; j++) {
                if (!subs[j].disabled) subs[j].checked = box.checked;
              }
            }
          });
        })();
        </script>
      HTML
    end

    private

    # <img> tag for an image in this plugin's assets/images, built by the page's own image_tag so the
    # URL is right on any Redmine version. '' (no image) if that isn't possible.
    def pcu_plugin_image(view, file, options = {})
      return '' unless view.respond_to?(:image_tag)
      view.image_tag(file, { plugin: 'redmine_parent_to_child_update', alt: '' }.merge(options)).to_str
    rescue => e
      Rails.logger.error("[PCU] Plugin image #{file} failed: #{e.class}: #{e.message}")
      ''
    end

  end
end
