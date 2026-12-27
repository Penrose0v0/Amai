# 功能对齐清单的依据

> [node-parity.md](../node-parity.md) §2 每一行的状态是凭什么写的。由三次逐行核对得出，之后补到的证据接在后面。
> 路径省略 `src/node/`；`P/` 等缩写见清单 §1。真机的原始记录在临时目录里，没有入库，这里写的是怎样重做与当时的结果。

共 273 行：

| | 已验证 | 有意不同 | 不适用 | 已实现未验证 | 未开始 |
|---|---|---|---|---|---|
| macOS | 200 | 10 | 0 | 30 | 33 |
| Windows | 198 | 16 | 10 | 16 | 33 |

## 2.1 感知：触发与调度

| 编号 | macOS | Windows | 依据 | 说明与还缺的 |
|---|---|---|---|---|
| T1 | 已验证 | 已验证 | core/src/perception/trigger/detector.rs：the_first_sample_is_only_a_baseline、a_counter_that_wraps_or_resets_is_just_a_change；platform/tests/mac_system_live.rs：counters_only_grow_and_carry_a_mouse_position；platform/src/windows/input.rs：mouse_messages_count_presses_and_scrolling_only；Windows 真机 win_system_desktop：presses_clicks_and_scrolling_are_counted；代码审查：没有键值与次数的字段或日志 |  |
| T2 | 已验证 | 已验证 | core/src/perception/trigger/detector.rs：any_mouse_button_is_one_click_with_the_mouse_location；core/src/perception/trigger/run/tests.rs：a_click_carries_the_mouse_location_at_discovery |  |
| T3 | 已验证 | 已验证 | core/src/perception/trigger/detector.rs：a_typing_pause_is_reported_once_after_the_last_change、typing_without_a_pause_is_reported_at_the_sustained_interval、a_scroll_stop_carries_the_location_of_the_last_scroll、scrolling_seen_through_the_counter_beat_ends_in_one_stop |  |
| T4 | 已实现未验证 | 已验证 | core/src/perception/trigger/detector.rs：a_different_process_is_an_app_switch、a_change_across_processes_is_one_app_switch_whichever_source_is_first；core/src/perception/trigger/run/tests.rs：switches_are_settled_and_merged；platform/src/macos/frontmost.rs：an_application_activated_again_is_reported_once；Windows 真机 win_system_desktop：switching_apps_and_windows_is_reported_once_each、the_shell_never_becomes_the_frontmost_app | macOS 只有收到过真实激活通知的记录，缺两个合成窗口来回切换的真机测试 |
| T5 | 已验证 | 已验证 | core/src/perception/trigger/detector.rs：another_window_of_the_same_process_is_a_window_switch；core/src/perception/coordinator/tests.rs：what_the_user_does_triggers_captures；Windows 真机 win_system_desktop：switching_apps_and_windows_is_reported_once_each | macOS 的适配器只报应用切换，与 Swift 相同（清单写明不接上不算缺失），检测器由单元测试覆盖；Windows 已接上 |
| T6 | 已验证 | 已验证 | core/src/perception/trigger/scheduler.rs：without_signals_there_is_one_capture_per_configured_interval、the_cap_does_not_stop_the_fallback_which_carries_the_waiting_reasons、the_fallback_does_not_cut_a_settle_wait_short、saver_keeps_only_the_fallback_at_three_times_the_interval |  |
| T7 | 已验证 | 已验证 | core/src/perception/trigger/scheduler.rs：captures_are_never_closer_than_the_minimum_interval、soft_reasons_alone_are_delayed_not_dropped、a_hard_reason_lifts_the_soft_minimum、captures_caused_by_activity_are_capped_per_minute、of_two_reasons_the_stronger_one_leads、signals_in_one_window_become_one_capture_with_the_strongest_reason |  |
| T8 | 已验证 | 已验证 | core/src/perception/trigger/scheduler.rs：switches_wait_for_the_animation、a_click_is_captured_after_the_interface_responds_and_carries_its_location、repeated_switches_restart_the_wait_up_to_a_cap |  |
| T9 | 已验证 | 已验证 | core/src/perception/trigger/run/tests.rs：a_blocked_system_reads_nothing_and_replays_nothing、leaving_the_paused_profile_starts_with_a_fresh_capture、saver_reads_no_counters_and_keeps_the_stretched_timer、losing_the_system_state_stops_capture、changes_of_system_state_and_power_take_effect_without_polling | 由事件唤醒代替 2 秒复查（已知差异） |
| T10 | 已验证 | 已验证 | core/src/perception/trigger/run/tests.rs：signals_merge_while_a_capture_is_in_flight、a_capture_that_never_returns_is_reported_once、a_capture_that_never_ends_is_cancelled_when_stopping |  |
| T11 | 已验证 | 已验证 | core/src/perception/coordinator/tests.rs：a_fixed_interval_ignores_what_the_user_does、without_usable_input_counters_it_captures_at_the_interval；core/src/perception/trigger/run/day.rs：a_whole_day_matches_the_swift_implementation_and_keeps_its_state_bounded；docs/benchmark.md §7.13（两版 1,194 次采集的时刻、触发原因、结果、跳过原因逐次相同） |  |

## 2.2 感知：截图与窗口

| 编号 | macOS | Windows | 依据 | 说明与还缺的 |
|---|---|---|---|---|
| S1 | 已实现未验证 | 已实现未验证 | platform/src/macos/screen.rs：one_failed_display_does_not_lose_the_others、errors_are_told_apart_and_carry_no_description、a_missing_reply_becomes_an_error；core/src/perception/coordinator/tests.rs：a_missing_permission_is_told_apart_from_a_pause；Windows 真机 win_screen_desktop：a_whole_display_is_captured_pixel_for_pixel | 两个平台都缺双屏真机；macOS 的真实截图测试（platform/tests/mac_screen_live.rs，7 项）因屏幕锁着、没有录屏权限还没有跑过 |
| S2 | 已实现未验证 | 已验证 | platform/src/macos/screen.rs：output_size_never_enlarges_and_is_even；core/src/perception/capturer/tests.rs：a_capture_is_stored_and_handed_on；core/src/perception/windows/image.rs：downscaling_keeps_even_sides_and_ignores_row_padding；platform/src/windows/screen.rs：sizes_are_even_and_never_enlarged；Windows 真机 win_screen_desktop：a_whole_display_is_captured_pixel_for_pixel、a_single_window_is_captured_without_what_covers_it | macOS 缺真机量尺寸（mac_screen_live：display_capture_geometry_and_scaling 未运行） |
| S3 | 已实现未验证 | 已实现未验证 | platform/src/macos/screen.rs：focus_is_the_display_showing_most_of_the_largest_window；core/src/perception/capturer/tests.rs：every_display_has_its_own_segment_and_history | 缺双屏真机 |
| S4 | 已实现未验证 | 已实现未验证 | core/src/perception/capturer/tests.rs：with_the_assistant_panel_in_front_the_app_behind_it_is_in_use；core/src/perception/privacy.rs:126（own_app_ids 进入排除规则）；app/src/main.rs:86；Windows 真机 win_screen_desktop：excluded_windows_never_reach_the_image（排除机制）；打好的 macOS 应用（`20b2d545`）打开主窗口、设置与助手时，系统窗口清单里自己的窗口全部被正式的排除规则挡住（`scripts/node/verify-instance.mjs`） | 没有在真机上开着助手面板采集过；排除的机制测过 |
| S5 | 已验证 | 已验证 | core/src/perception/capturer/tests.rs：a_screen_that_did_not_change_is_stored_again_but_marked、every_display_has_its_own_segment_and_history；core/src/perception/fingerprint.rs：same_layout_with_different_text_is_a_different_screen、a_blinking_cursor_and_a_ticking_clock_stay_the_same_screen、content_of_covering_windows_does_not_count |  |
| S6 | 已验证 | 已验证 | core/src/perception/capturer/tests.rs：failures_back_off_and_a_success_starts_over；core/src/perception/trigger/scheduler.rs：repeated_failures_wait_longer_each_time_and_success_resets_the_wait、resuming_retries_at_once |  |
| S7 | 已实现未验证 | 已实现未验证 | core/src/perception/capturer/tests.rs：every_display_has_its_own_segment_and_history；core/src/perception/spool/tests.rs：displays_write_separate_segments | 缺真机插拔 |
| S8 | 有意不同 | 有意不同 | core/src/perception/coordinator/tests.rs：repeated_failures_are_reported_and_forgotten_after_a_success、a_missing_permission_is_told_apart_from_a_pause、the_state_is_published_only_when_it_changes、nothing_is_captured_until_someone_asks；core/src/perception/coordinator.rs（current_state、metrics） | 没有单独的"已停止"，理由见清单 §4.1。其余状态与次数、间隔、缓冲占用都在，不含内容 |
| S9 | 已验证 | 已验证 | core/src/perception/windows/inventory.rs：small_windows_occlude_and_nearly_transparent_ones_are_ignored、windows_showing_only_a_sliver_are_dropped、other_layers_are_neither_kept_nor_occluding；Windows 真机 win_screen_desktop：layers_opacity_and_owners_are_reported | Windows 上 120×80 是物理像素（高分屏上比 macOS 的点小） |
| S10 | 已实现未验证 | 已验证 | core/src/perception/windows/image.rs：the_covered_part_of_a_window_is_black、a_fully_visible_window_is_cropped_without_copying、a_window_on_another_display_or_too_small_to_read_has_no_image；Windows 真机 win_screen_desktop：excluded_windows_never_reach_the_image、windows_with_system_frames_line_up_and_maximized_ones_too | macOS 缺两个重叠的合成窗口的真机测试 |
| S11 | 已实现未验证 | 已验证 | core/src/perception/windows/inventory.rs：the_frontmost_apps_topmost_kept_window_is_focused、an_excluded_window_leaves_only_its_visible_region_and_still_occludes；Windows 真机 win_system_desktop：switching_apps_and_windows_is_reported_once_each、the_shell_never_becomes_the_frontmost_app | macOS 缺真机 |
| S12 | 已验证 | 已验证 | core/src/perception/trigger/scheduler.rs：a_flood_collapses_into_one_capture_with_a_bounded_payload；core/src/perception/capturer/tests.rs：an_event_in_a_window_reads_its_tree_again |  |
| S13 | 已验证 | 已验证 | core/src/perception/capturer/tests.rs：one_capture_handles_a_limited_number_of_windows；core/src/perception/extraction/tests.rs：a_backlog_defers_recognition_to_the_raw_frames、the_queue_is_bounded |  |

## 2.3 感知：变化检测、文字识别与控件树

| 编号 | macOS | Windows | 依据 | 说明与还缺的 |
|---|---|---|---|---|
| R1 | 已验证 | 已实现未验证 | platform/tests/mac_screen_images.rs：recognizes_chinese_english_and_japanese；platform/src/macos/vision.rs：rows_read_from_left_to_right、a_dense_column_does_not_collapse_into_one_row；docs/benchmark.md §7.13（字符错误率 1.30%，Swift 1.32%；渲染样本错字数相同）；同 30 张图 212 行两版的文字、次序、置信度、位置逐一相同；Windows 真机 rendered_text_is_read_with_its_position与 docs/benchmark.md §7.13 的 Windows 对照（集成分支） | Windows 已量：同样的图 0.56%，渲染样本 4.9%，Windows 字体的小字号中文 8–10%；门槛未定（§3.2 待定），繁体与缺语言包的情形没有真机记录；没有置信度（§4） |
| R2 | 已验证 | 已验证 | core/src/perception/extraction/tests.rs：batches_arrive_complete_and_in_order；core/tests/seal_text.rs：lines_keep_their_place_and_confidence_after_a_replacement；core/tests/seal_deferred.rs：positions_and_the_image_are_relative_to_the_whole_window；platform/tests/mac_screen_images.rs：recognizes_chinese_english_and_japanese；两个平台的真实识别 + 合成桌面：存下的图里黑条正好盖住凭据那一行（macOS 本次实测；Windows 是真实的 Windows Node 上传的图）；E5 在 Windows 真机重测，涂黑的行与设备上不一致的图 0 |  |
| R3 | 已验证 | 已验证 | core/src/perception/extraction/tests.rs：an_unchanged_window_keeps_its_text；core/src/perception/windows/changes.rs：every_cell_of_the_table_under_every_budget、each_result_is_compared_with_the_image_it_came_from、small_changes_that_add_up_are_caught |  |
| R4 | 已验证 | 已验证 | core/src/perception/windows/changes.rs：too_many_consecutive_reuses_force_one_redo、the_count_limit_waits_for_the_minimum_interval_and_the_duration_limit_does_not |  |
| R5 | 已验证 | 已验证 | core/src/perception/extraction/tests.rs：a_failed_recognition_is_tried_again；core/src/perception/windows/changes.rs：an_extraction_that_was_never_recorded_is_asked_for_again；platform/tests/mac_vision_reload.rs：真的删掉编译好的模型，识别自己恢复；platform/src/macos/vision.rs：models_are_reloaded_less_often_while_it_does_not_help | 比 Swift 多一层：macOS 上系统编译好的模型在运行中被清理之后，Swift 版每次识别都失败，直到重新启动；这里重新载入一次，十几秒后恢复 |
| R6 | 已验证 | 已验证 | core/src/perception/heavy_work.rs：heavy_work_waits_for_a_profile_that_is_not_saving_power；core/src/perception/coordinator/tests.rs：recognition_waits_while_saving_power；core/src/perception/extraction/tests.rs：recognition_waits_while_heavy_work_is_not_allowed |  |
| R7 | 已实现未验证 | 有意不同 | platform/src/macos/accessibility.rs：the_application_is_asked_only_for_its_windows、without_permission_nothing_is_asked、the_own_process_is_never_queried；代码审查：platform/src/macos/accessibility.rs 只调用读取；Windows：platform/src/windows/engine.rs 文件头、实验室记录 1227-022829-84747、1227-013604-71599 | macOS 没有辅助功能权限，没有对真实应用比较读取前后。Windows 会打开到过前台的 Chromium 应用的网页控件树（§4），并说明了代价；不向它要文字模式 |
| R8 | 已验证 | 已验证 | core/src/ax/tests.rs：every_limit_stops_the_read_and_is_reported、text_is_counted_in_characters_as_people_see_them、an_app_that_stops_answering_midway_leaves_what_was_read；core/src/perception/windows/accessibility.rs：an_app_that_hangs_does_not_count_against_the_others；platform/src/macos/ax.rs：nothing_is_sent_after_the_deadline；core/src/platform.rs:222（AxReadLimits 的缺省值与 Swift 相同）；Windows 真机 win_system_desktop：a_hung_window_fails_fast_and_others_still_read | Windows 的兜底是时限加两次 200 毫秒的询问，不是 500 毫秒 |
| R9 | 已验证 | 已验证 | core/src/ax/tests.rs：only_what_is_visible_is_kept、content_scrolled_out_of_a_scroll_area_stays_out、tables_are_walked_through_their_visible_rows；platform/src/macos/accessibility.rs：long_text_areas_give_only_the_visible_part、only_the_visible_rows_of_a_table_are_visited；macOS：产品代码读同一进程里真实的 AppKit 控件，只有可见的行与文字；Windows 真机 win_system_desktop：a_tree_has_what_is_visible_and_no_passwords | macOS 没有跨进程读过（没有辅助功能权限） |
| R10 | 已验证 | 有意不同 | core/src/ax/tests.rs：windows_are_matched_by_position_and_told_apart_by_title；platform/src/macos/accessibility.rs：stacked_windows_are_told_apart_by_title_or_not_at_all | Windows 直接由窗口句柄取控件树，不需要配对（platform/src/windows/accessibility.rs 文件头） |
| R11 | 已验证 | 已验证 | core/src/perception/windows/accessibility.rs：what_was_read_while_the_focus_moved_is_not_used；core/src/perception/capturer/tests.rs：control_trees_are_kept_only_when_the_focus_stayed_the_same |  |
| R12 | 已验证 | 已验证 | core/src/ax/tests.rs：slower_apps_wait_longer_between_reads、one_slow_read_does_not_demote_a_fast_app、a_read_cut_short_by_time_counts_as_the_slowest、the_focused_window_waits_at_most_a_few_seconds；core/src/perception/windows/accessibility.rs：a_slow_app_uses_up_only_its_own_budget |  |
| R13 | 已验证 | 已验证 | core/src/perception/windows/accessibility.rs：the_focused_window_comes_first_and_the_rest_have_a_quota、a_batch_stops_reading_when_its_time_is_used_up |  |
| R14 | 已验证 | 已验证 | core/src/perception/windows/changes.rs：every_cell_of_the_table_under_every_budget、a_read_owed_because_of_an_event_survives_a_batch_without_budget；core/src/perception/capturer/tests.rs：an_event_in_a_window_reads_its_tree_again |  |

## 2.4 感知：原始缓冲、电源与系统状态

| 编号 | macOS | Windows | 依据 | 说明与还缺的 |
|---|---|---|---|---|
| B1 | 已验证 | 已验证 | core/src/perception/spool/tests.rs：a_new_segment_starts_when_the_current_one_is_full_too_old_or_of_another_size、displays_write_separate_segments、only_the_user_can_enter_the_directory_even_if_it_was_left_open；platform/tests/mac_screen_frames.rs（9 项）；macOS 磁盘占用：同一组场景 1.27 MB，Swift 1.26 MB（docs/benchmark.md §7.13）；Windows 真机：platform/src/windows/frames.rs 的测试；Windows 真机上完整的 Node 连续记录 25 分钟（合成的桌面，release）：原始缓冲 1.18 MB，合每屏幕小时 2.8 MB；同样的桌面在 macOS 上 64 分钟 2.6 MB，合 2.4 MB（12-27） | Windows 的格式是按组的 H.264，见清单 §4.2。整页都在变时每帧 80–88 KB |
| B2 | 已验证 | 已验证 | core/src/perception/spool/tests.rs：segments_left_by_a_crash_are_recovered_or_marked_broken；platform/tests/mac_screen_frames.rs：an_interrupted_segment_keeps_its_complete_fragments；本次实测：kill -9 正在采集的 Node 再启动，recovered=1、broken=0，36 帧里读得回 30 帧；Windows 真机 a_killed_process_leaves_what_was_written、what_follows_a_damaged_frame_is_cut、an_interrupted_segment_keeps_every_group_that_was_written（集成分支上的新格式） | Windows 是分段一级的强制结束，至多丢掉还没写下的一组（30 帧）；整个 Node 被结束后重启只在 macOS 上做过 |
| B3 | 已验证 | 已验证 | core/src/perception/spool/tests.rs：whatever_is_older_than_the_limit_is_removed、a_segment_still_being_written_survives_cleaning_up_yesterday、over_capacity_the_oldest_segments_go_first_and_the_index_stays；core/src/perception/coordinator/tests.rs：expired_frames_are_deleted_even_if_nothing_is_recorded | 比 Swift 严：满 72 小时的分段逐个删，不等整天的目录过期 |
| B4 | 已验证 | 已验证 | core/src/perception/spool/tests.rs：index_lines_keep_the_format_already_on_disk、a_skipped_capture_leaves_only_its_reason、a_half_written_line_does_not_swallow_the_next_one | 损坏的行不影响别的行，但不计数；按时间段删除时，读不出时刻的行一并去掉（Swift 留着） |
| B5 | 已验证 | 已验证 | core/src/perception/spool/tests.rs：frames_can_be_read_back_once_their_segment_is_finished、references_cannot_point_outside_the_spool；core/tests/seal_deferred.rs：a_frame_still_being_written_is_looked_at_again_later | 收尾时改名失败的 .part 一直算“等待”，下次启动时恢复；Swift 满 15 分钟就算过期，见 gaps |
| B6 | 已验证 | 已验证 | core/src/perception/spool/tests.rs：erasing_removes_the_records_in_range_and_every_segment_they_touch、erasing_counts_the_whole_second_of_a_record、segments_unknown_to_the_index_are_erased_by_the_time_they_were_written；core/src/perception/capturer/tests.rs：erasing_removes_the_frames_and_nothing_from_before_arrives_afterwards；core/src/node/tests.rs：what_is_recorded_reaches_the_hub_and_can_be_deleted_everywhere；ui/e2e-node/recording.spec.ts（真的 Node 与 Hub）；Windows 真机：`core` 的全部测试连真实的 Hub 通过（12-27，单元 567 项，集成 113 项）；Windows 真机 `e2e-node` 的 recording.spec.ts 通过（删除后画面、文字、数据库里都没有） |  |
| B7 | 有意不同 | 有意不同 | core/src/perception/interaction.rs：switches_are_counted_once_and_not_while_paused；core/src/perception/coordinator/tests.rs：pausing_takes_effect_at_once_and_leaves_placeholders | 只计数，不落盘，也就没有应用名要隐去（已知差异） |
| B8 | 已验证 | 已验证 | core/src/perception/power.rs：supply_and_charge_decide_the_profile、low_power_mode_and_heat_only_make_it_more_frugal、saver_stretches_the_interval_and_paused_has_none、the_monitor_reads_at_once_then_every_30_seconds_until_dropped；core/src/perception/coordinator/tests.rs：a_nearly_empty_battery_stops_capturing_until_it_is_charged；platform/tests/mac_system_live.rs：power_matches_pmset；platform/src/windows/power.rs：a_laptop_reports_its_battery_and_saver、unknown_values_count_as_a_desktop_on_mains_power | Windows 没有热状态（§4） |
| B9 | 已验证 | 已实现未验证 | core/src/perception/system_state.rs：each_state_blocks_and_opening_waits_for_the_screen_to_settle、every_reason_must_end_before_the_gate_opens、unlocking_recovers_from_a_missed_wake_notification、a_session_that_is_already_locked_blocks_from_the_first_moment；core/src/perception/coordinator/tests.rs：locking_the_screen_puts_everything_away_until_it_has_settled_again；platform/src/windows/system_events.rs：each_change_is_reported_once_in_order、a_disconnected_session_is_looked_at_again、the_current_state_is_known_before_subscribing_returns；macOS 真机：收到过真实的锁屏、屏保事件；屏幕锁着时完整的 Node 运行 40 秒（画面是合成的，锁屏状态问真正的系统），没有画面、窗口与文字，对照照常采集 11 次 | Windows 缺同样的一次：锁屏后运行 amai-node-probe serve --record --real system（6dd084ad），见 gaps |
| B10 | 已验证 | 已验证 | core/src/perception/coordinator/tests.rs：pausing_takes_effect_at_once_and_leaves_placeholders、pausing_before_ever_recording_leaves_placeholders_as_well、placeholders_do_not_thin_out_while_saving_power、stopping_is_final、the_last_request_wins、what_was_captured_is_delivered_before_stopping |  |

## 2.5 隐私：fail-closed 不变式

| 编号 | macOS | Windows | 依据 | 说明与还缺的 |
|---|---|---|---|---|
| V1 | 已验证 | 已验证 | core/src/perception/windows/inventory.rs：a_window_whose_owner_cannot_be_resolved_is_excluded；core/src/perception/windows/privacy.rs：a_window_whose_owner_is_unknown_is_excluded_before_anything_else；core/src/perception/capturer/tests.rs：excluded_windows_never_leave_the_capture；core/src/perception/live/tests/privacy.rs：an_excluded_front_window_is_neither_captured_nor_read |  |
| V2 | 已验证 | 已验证 | core/src/perception/windows/privacy.rs：unreadable_titles_exclude_the_window_whenever_a_rule_depends_on_them、a_rule_without_a_title_excludes_the_whole_app_even_when_titles_are_unreadable |  |
| V3 | 已验证 | 已验证 | platform/src/macos/windows.rs：an_entry_that_cannot_be_judged_is_rejected；core/src/perception/capturer/tests.rs：a_capture_ruled_out_by_privacy_leaves_only_the_reason、a_window_list_that_does_not_answer_counts_as_unavailable；platform/tests/mac_screen_live.rs：the_window_list_is_never_silently_empty；core/src/perception/live/tests/privacy.rs：nothing_is_read_when_the_window_list_is_unavailable | 一块显示器也没有时不留占位（a_dark_screen_is_not_a_failure，已知差异：熄屏不算失败），同样什么都不采 |
| V4 | 已验证 | 有意不同 | platform/src/macos/screen.rs：windows_without_any_application_are_not_captured_while_something_is_excluded（本次新增，10107a7f） | Windows 不列应用：逐个窗口取归属，取不到就排除，窗口清单取不到就不采（§4） |
| V5 | 已验证 | 已验证 | core/src/perception/windows/exclusion.rs：windows_that_appear_or_move_during_the_capture_are_blacked_out_in_both_places、a_window_that_becomes_excluded_during_the_capture_is_treated_as_excluded_throughout、floating_windows_of_apps_excluded_by_name_never_reach_the_picture；core/src/perception/windows/inventory.rs：small_and_partly_covered_excluded_windows_are_fully_blacked_out、floating_windows_of_excluded_apps_are_blacked_out_unless_the_system_already_removed_them；Windows 真机 win_screen_desktop：excluded_windows_never_reach_the_image、protected_windows_hide_nothing_and_show_nothing；本次实测：原始缓冲的帧里被排除的窗口是黑的 |  |
| V6 | 已验证 | 已验证 | core/src/perception/windows/exclusion.rs：a_display_of_unknown_geometry_is_kept_only_when_nothing_has_to_be_masked；core/src/perception/capturer/tests.rs：a_picture_that_cannot_be_masked_is_discarded；core/src/perception/windows/image.rs：positions_that_cannot_be_computed_fail_instead_of_masking_nothing、blackout_covers_the_blurred_edge_of_a_scaled_screenshot |  |
| V7 | 已验证 | 已验证 | core/src/perception/capturer/tests.rs：a_control_operation_discards_the_capture_in_progress、a_pause_while_storing_stops_before_the_next_screen、pausing_finishes_the_segment_and_drops_what_waits_for_recognition；core/src/perception/extraction/tests.rs：a_control_operation_discards_everything_before_it、a_control_operation_discards_a_batch_that_waits_for_nothing |  |
| V8 | 已验证 | 已验证 | core/src/perception/capturer/tests.rs：a_capture_ruled_out_by_privacy_leaves_only_the_reason、an_excluded_app_behind_the_assistant_panel_still_rules_out_the_capture；core/src/perception/privacy.rs：secure_input_that_cannot_be_determined_is_treated_as_active；macOS 真机：密码框有焦点（锁屏界面自己的，系统的安全输入由它打开）时完整的 Node 运行 40 秒，画面是合成的，安全输入问真正的系统：只有 11 个 secureInput 占位，没有画面、窗口与文字，对照照常采集 11 次；前台是被排除的应用：本次实测 10 次采集全部跳过，只留原因与空闲秒数；Windows 真机 win_system_desktop：secure_input_follows_the_focus、secure_input_is_cheap_while_nothing_happens_and_unknown_when_the_app_hangs；Windows 实验室：WinForms、WPF、Electron、Chrome、Edge、WebView2；Windows 真机 probe/tests/win_secure_input.rs：真实的密码框有焦点的 16 秒里只有 4 个 secureInput 占位，没有内容；前后照常采集 9 次（12-27） | Windows 的 Firefox：Amai 第一次问之前就在密码框里的焦点原来会答"没有"，已改为不知道就按有处理 |
| V9 | 已验证 | 已验证 | core/src/ax/tests.rs：password_fields_are_located_but_never_read；core/tests/seal_images.rs：credential_lines_and_password_fields_are_blacked_out；platform/src/macos/accessibility.rs：password_fields_are_located_but_never_asked_for_text；macOS：产品代码读同一进程里真实的密码框，有位置、没有文字；Windows 真机 win_system_desktop：a_tree_has_what_is_visible_and_no_passwords | macOS 没有跨进程读过（没有辅助功能权限） |
| V10 | 已验证 | 已验证 | core/src/ax/tests.rs：a_password_field_without_a_position_is_flagged；core/tests/seal_images.rs：a_secret_whose_place_is_unknown_withholds_the_image、password_fields_found_before_the_reading_stopped_are_still_hidden、positions_that_do_not_fit_the_picture_withhold_the_image；core/tests/seal_text.rs：password_fields_count_as_checked_only_when_the_whole_tree_was_read | 比 Swift 严：密码框的位置落在窗口外时整张不存 |
| V11 | 已验证 | 已验证 | core/tests/seal_images.rs：credential_lines_and_password_fields_are_blacked_out、the_wider_image_rules_apply、nothing_of_the_hidden_pixels_survives_downscaling、an_unreadable_picture_is_withheld、a_failing_encoder_withholds_the_image、pixels_outside_the_window_are_not_kept；合成桌面 + 真实识别与编码，解码后凭据那一行全黑（macOS 本次实测；Windows 见 R2）；画面里有凭据的 31 张图全部带涂黑（macOS 20、Windows 11）；Windows 真机重测 E5：1080p、2x 完整的凭据没遮住 4.2%，截断的 40.1%（macOS 6.1%、43.2%） | 识别不出来的凭据仍会漏，比例与 Swift 相当（1x 时 Windows 10.2%，macOS 9.5%），是规则路线的已知上限 |
| V12 | 已验证 | 已验证 | core/src/seal/tests.rs：a_failed_redaction_withholds_only_what_it_was_about；core/tests/seal_text.rs：every_vector_is_sealed_exactly_as_the_rules_redact_it、benchmark_canaries_do_not_leak、a_key_split_across_nodes_is_still_removed |  |
| V13 | 已验证 | 已验证 | core/tests/seal_text.rs：every_batch_names_the_rules_it_went_through；core/tests/outbox_hub.rs：the_hub_checks_l4_again_and_what_it_cannot_take_yet_does_not_hold_up_the_rest；Windows Node 上传到真实 Hub 的 227 个文本块都带 rules-3 | 新版总有检测器，“没有检测器”的状态不会出现 |
| V14 | 已验证 | 已验证 | core/tests/seal_deferred.rs：windows_excluded_by_the_rules_in_force_now_get_no_text、the_result_is_the_same_as_if_it_had_been_recognized_live、a_picture_that_is_gone_or_unusable_is_given_up_with_the_reason |  |
| V15 | 已验证 | 已验证 | core/src/preferences.rs：images_are_not_stored_until_a_hub_allows_it；core/src/node/tests.rs：what_is_recorded_reaches_the_hub_and_can_be_deleted_everywhere |  |
| V16 | 已验证 | 已验证 | core/tests/outbox_hub.rs：a_paired_device_uploads_and_goes_on_after_the_hub_restarts；core/src/perception/extraction/tests.rs：a_control_operation_discards_everything_before_it；core/tests/outbox_logs.rs；core/tests/outbox_hub.rs；本次实测（macOS，合成桌面 + 真实 Hub，kill -9 之后与重启之后各一次）：Node 与 Hub 的全部文件与日志里，凭据与被排除应用的文字都是 0 处，普通文字找得到；Windows Node 上传到 Mac 上的 Hub：同样 0 处，数据库里是 [已脱敏]；Windows 真机：4 次运行的 633 个文件里，凭据与被排除应用的文字 0 处，普通文字找得到（12-27） |  |
| V17 | 已验证 | 已验证 | core/tests/outbox_hub.rs：nothing_from_an_erased_range_is_sent_or_kept_although_uploads_are_under_way、an_erase_waits_for_the_hub_across_a_restart_goes_first_and_leaves_other_devices_alone、an_erase_made_on_the_hub_reaches_what_a_device_still_holds、a_device_that_may_only_report_cannot_erase_for_every_device、text_that_is_recognized_later_completes_what_was_uploaded_before；Windows 真机：`core` 的全部测试连真实的 Hub 通过（12-27，单元 567 项，集成 113 项） |  |
| V18 | 已验证 | 已验证 | core/tests/hub_tls.rs：requests_go_only_to_the_holder_of_the_pinned_certificate、the_right_certificate_without_its_key_is_refused、every_connection_is_checked；core/tests/hub_integration.rs：another_certificate_is_refused_before_anything_is_sent_also_after_a_good_connection；core/tests/hub_join.rs：a_hub_that_cannot_prove_it_knows_the_code_is_not_trusted；core/src/hub/pairing/proof.rs：another_certificate_or_code_changes_the_proof；Windows 真机：`core` 的全部测试连真实的 Hub 通过（12-27，单元 567 项，集成 113 项） |  |
| V19 | 已验证 | 已验证 | core/src/perception/live/tests/privacy.rs：an_excluded_front_window_is_neither_captured_nor_read、windows_of_excluded_apps_are_black_in_every_picture_of_the_screen、a_front_window_that_becomes_excluded_while_being_read_is_not_returned、new_rules_apply_to_what_was_kept_and_void_reads_in_progress；core/tests/seal_egress.rs：whatever_cannot_be_checked_is_not_sent；core/src/node/assistant.rs：everything_read_from_the_screen_is_checked_before_it_leaves、a_secret_on_the_screenshot_is_blacked_out_or_the_screenshot_is_withheld、a_screenshot_is_withheld_when_a_password_manager_was_in_front_before_or_after |  |
| V20 | 已验证 | 已验证 | core/src/perception/live/tests/privacy.rs：debug_output_has_no_content；app/src/panics.rs：a_panic_leaves_its_place_but_not_its_message；core/tests/capture_logs.rs；core/tests/outbox_logs.rs；core/tests/seal_logs.rs；本次实测：RUST_LOG=trace 的日志里没有任何内容；逐处看过 core、platform、app 的全部 tracing 调用；Windows 真机两次合成桌面运行的日志（main/1227-044228-63588、serve-cross/err.txt）只有状态与错误类别 |  |
| V21 | 已验证 | 已验证 | core/src/perception/coordinator/tests.rs：nothing_is_captured_until_someone_asks；core/src/node/tests.rs：the_users_choice_survives_a_restart、data_of_an_older_version_stops_recording；core/src/node/connection.rs：only_a_hub_with_nowhere_to_put_the_records_stops_the_capture；core/src/preferences.rs：capture_resumes_only_what_the_user_chose；ui/e2e-node/recording.spec.ts（暂停、退出、再启动仍是暂停）；Windows 真机打包后的应用：退出、登录时启动后仍是暂停，没有录到屏幕 |  |
| V22 | 有意不同 | 有意不同 | core/src/node/tests.rs：recording_is_not_resumed_with_an_unreadable_exclusion_list；core/src/config/tests.rs：unreadable_exclusions_are_never_treated_as_the_defaults、a_file_that_is_not_json_is_reported_and_left_alone、a_file_that_cannot_be_opened_is_not_a_new_installation、one_bad_value_does_not_discard_the_rest | 清单本身写明的差异；另外其余的字段逐项回退，只有排除规则读不懂时才不恢复采集 |

## 2.6 隐私：规则与名单

| 编号 | macOS | Windows | 依据 | 说明与还缺的 |
|---|---|---|---|---|
| X1 | 已验证 | 已验证 | core/src/config/tests.rs：defaults_exclude_the_password_managers_of_the_platform、new_default_exclusions_are_added_once；core/src/perception/privacy.rs：default_lists_cover_password_managers_on_both_platforms |  |
| X2 | 已验证 | 已验证 | core/src/perception/privacy.rs：excluded_apps_match_by_id_or_name_without_regard_to_case、packaged_windows_apps_match_by_package_name_whatever_the_publisher_hash_and_entry_point；本次实测：按应用名排除（大小写不同），在前台时整次跳过，在后台时涂黑 | 标识不区分大小写（清单写明的差异） |
| X3 | 已实现未验证 | 已验证 | core/src/perception/windows/privacy.rs：title_rules_ignore_case_and_width_and_stay_within_their_app；core/src/perception/capturer/tests.rs：excluded_windows_never_leave_the_capture；本次实测（macOS，合成桌面 + 完整的 Node）：标题规则命中的窗口在整屏画面里是黑的，没有单窗口的图与文字；Windows 真机 platform/tests/win_screen_desktop.rs：excluded_windows_never_reach_the_image（真实的三个合成窗口，规则写的是小写半角、标题是全角大写；由规则算出范围，截图里没有一个像素属于它，后面与前面的窗口逐像素正确，12-27）；core/src/perception/windows/privacy.rs：untitled_windows_are_excluded_together_with_the_window_they_belong_to（没有标题的菜单与地址栏建议跟着所属的窗口）；core/src/perception/windows/inventory.rs：excluded_windows_are_kept_out_of_the_picture_even_when_completely_covered | macOS 缺：屏幕解锁时用真实的截图跑一次。涂黑由核心在前后两次清单之间做，用合成的画面测过；完全被盖住的窗口也不进入画面（§4.1），两个平台的真机测试写好了，还没有跑过 |
| X4 | 已实现未验证 | 已验证 | core/src/perception/windows/privacy.rs：private_browsing_windows_are_recognized_by_common_wordings、ordinary_browser_windows_and_other_apps_are_kept；core/src/perception/capturer/tests.rs：private_windows_named_only_by_accessibility_are_excluded；core/src/perception/windows/private.rs：a_private_window_stays_private_for_as_long_as_it_exists；界面的说明：ui/src/windows/settings/pages/perception.tsx:138；Windows 真机 platform/tests/win_private_browsing.rs：Chrome 与 Edge，英、中、日三种界面语言，无痕与普通窗口各一，都没有到过前台，第一次就判断正确，每次 2–11 毫秒（12-27）；core/src/perception/windows/private.rs：没有核对到的先排除，至多 60 秒；core/src/perception/windows/privacy.rs：untitled_windows_are_excluded_together_with_the_window_they_belong_to（没有标题的菜单与地址栏建议跟着所属的窗口） | macOS 缺：Chrome、Edge、Firefox、Safari 的无痕窗口各开一次。两个平台上 Brave、Vivaldi、Opera、Firefox 的真机都没有看过 |
| X5 | 已验证 | 已验证 | core/src/perception/coordinator/tests.rs：new_rules_and_a_new_interval_apply_at_once；core/src/perception/live/tests/privacy.rs：new_rules_apply_to_what_was_kept_and_void_reads_in_progress；本次实测（macOS，合成桌面 + 完整的 Node）：改 config.json 后重新启动，新命中的应用与窗口没有新的观察，画面里是黑的；ui/e2e-node/exclusions.spec.ts：在配置里新排除一个应用与一个窗口，重新打开后没有它们的标题与文字（macOS 与 Windows 真机，12-27） | 设置页只读、改配置文件后重启生效，与 Swift 相同（Coordinator::apply 没有正式的调用方）。只排除了一个窗口的应用，仍会记下它当时在前台（只有应用名），与 Swift 相同 |
| X6 | 已验证 | 已验证 | core/tests/rules_vectors.rs：every_vector_matches、redacting_twice_changes_nothing；core/tests/rules_vectors.rs；core/tests/rules_redaction.rs；core/tests/rules_misread.rs：读错的凭据；benchmark.md §7.13 的三组画面；windows/accessibility.rs：这一次没有读到控件树时仍认得以前见过的 | 比 Swift 多一层：识别出的文字里，前缀读错、断开或折行的凭据也换掉（完整可见的，漏掉的由两到三成降到 1%–7%）；同一个窗口的控件树里有完整的凭据时，只露出一截的也换掉。没有读错、也没有这样的凭据时，结果逐字相同 |
| X7 | 已验证 | 已验证 | core/tests/rules_redaction.rs：lines_to_mask_cover_hits_wrapped_tails_and_random_strings；core/tests/seal_images.rs：the_wider_image_rules_apply；core/tests/rules_vectors.rs（mask 的向量）；core/tests/rules_misread.rs、seal_images.rs | 比 Swift 多涂：读错的、只露出一截而控件树里有完整一份的凭据所在的行，控件树里文字含凭据而不大的元素 |
| X8 | 已验证 | 已验证 | core/src/rules/l4.rs：the_app_list_is_the_shared_one、password_managers_are_local_only_regardless_of_case；core/tests/rules_vectors.rs（l4 的向量） | 三边都已经是 rules-3（Swift 的 RuleCloudProhibitionDetector.swift:19、src/hub/internal/textrules/l4.go:12），清单写的 rules-2 过时 |

## 2.7 封装与事后识别

| 编号 | macOS | Windows | 依据 | 说明与还缺的 |
|---|---|---|---|---|
| K1 | 已验证 | 已验证 | core/tests/seal_text.rs: lines_keep_their_place_and_confidence_after_a_replacement、positions_are_dropped_when_lines_no_longer_match、oversized_text_is_cut_between_characters_and_marked、benchmark_canaries_do_not_leak、every_vector_is_sealed_exactly_as_the_rules_redact_it | Windows 没有置信度（§4）。截短时 Swift 丢掉全部坐标，新版保留没被截到的行的坐标（Hub 对截短的观察不出图，不影响隐私） |
| K2 | 已验证 | 已验证 | core/tests/seal_text.rs: a_key_split_across_nodes_is_still_removed、accessibility_blocks_carry_roles_positions_and_the_focus、accessibility_content_beyond_the_limits_is_dropped_and_marked、accessibility_keeps_its_state_and_reason |  |
| K3 | 已验证 | 已验证 | core/tests/seal_images.rs: credential_lines_and_password_fields_are_blacked_out、a_partly_visible_window_is_placed_on_a_canvas_of_the_whole_window、nothing_of_the_hidden_pixels_survives_downscaling、the_canvas_has_a_limit、the_digest_depends_only_on_the_sealed_pixels；core/tests/outbox_hub.rs: protected_lines_are_where_the_hub_masks_them（这次补上）；Windows 真机：`core` 的全部测试连真实的 Hub 通过（12-27，单元 567 项，集成 113 项） | 涂黑的区域有一部分在窗口外时整张不存，比 Swift 严 |
| K4 | 已验证 | 已验证 | core/tests/seal_images.rs: only_freshly_recognized_windows_with_a_picture_have_an_image_to_seal |  |
| K5 | 有意不同 | 有意不同 | core/src/node/sealing.rs；core/src/perception/extraction.rs（IMAGE_BATCHES=3、CAPACITY=16、dropped_batches）；a_full_queue_makes_the_sender_wait_and_stopping_writes_what_is_queued | 没有"8 张、48 MB"的队列：文字与图像在同一条阻塞线程上一起封装并落盘，写不过来时让上一级等，上一级（识别）自己有上限，满了丢整批并计数。代码注释写了理由；内存上限由识别一级的 3 批图像保证 |
| K6 | 已验证 | 已验证 | core outbox_wire: encoding_matches_the_recorded_reference_byte_for_byte、every_contract_field_is_accounted_for；batch_ids_are_uuid_v7_and_sort_by_time；core/tests/outbox_equivalence.rs；E23；两台真机：Windows 的 104 次采集全部入库 |  |
| K7 | 已验证 | 已验证 | core/src/seal/tests.rs: the_time_zone_is_an_iana_name_or_empty；core/src/seal/mod.rs:73,206（jiff 换算）；两台真机：Windows 的采集在 Hub 里都是 Asia/Tokyo |  |
| D1 | 已验证 | 已验证 | core/tests/seal_deferred.rs；core/src/outbox/tests: surfaces_with_the_same_picture_wait_for_one_recognition、a_surface_whose_leader_is_gone_waits_on_its_own、a_completion_brings_its_picture_along |  |
| D2 | 已验证 | 已验证 | core/tests/seal_deferred.rs |  |
| D3 | 已验证 | 已验证 | core/tests/seal_deferred.rs |  |
| D4 | 已验证 | 已验证 | core/tests/seal_deferred.rs；core/tests/outbox_hub.rs: text_that_is_recognized_later_completes_what_was_uploaded_before；Windows 真机：`core` 的全部测试连真实的 Hub 通过（12-27，单元 567 项，集成 113 项） |  |
| D5 | 已验证 | 已验证 | core/tests/seal_deferred.rs；core/src/outbox/tests |  |

## 2.8 发件箱与同步

| 编号 | macOS | Windows | 依据 | 说明与还缺的 |
|---|---|---|---|---|
| O1 | 已验证 | 已验证 | core outbox/tests: a_write_interrupted_before_its_commit_leaves_no_record_and_no_file、a_crash_in_the_middle_of_a_write_keeps_what_was_committed、everything_on_disk_is_private_to_the_user；E23（kill -9 Node ×3）；Windows 真机：`core` 的全部测试连真实的 Hub 通过（12-27，单元 567 项，集成 113 项）；`probe hub-check` 在 Windows 上强行结束 Node 三次，记录不丢不重 | Windows 的权限靠用户目录的 ACL |
| O2 | 已验证 | 已验证 | core outbox/tests: sequence_numbers_and_the_stream_survive_reopening、an_unreadable_outbox_is_moved_aside_until_it_expires_or_something_is_erased、an_outbox_that_is_only_temporarily_unusable_is_not_moved_aside |  |
| O3 | 已验证 | 已验证 | core outbox/tests: over_the_record_limit_the_oldest_become_a_gap_in_their_place、over_the_byte_limit_images_go_first_with_their_own_gap、records_past_the_retention_period_become_a_gap_even_without_new_ones |  |
| O4 | 已验证 | 已验证 | 同 O3；core/tests/outbox_hub.rs: a_device_that_could_not_keep_everything_says_what_is_missing；Windows 真机：`core` 的全部测试连真实的 Hub 通过（12-27，单元 567 项，集成 113 项） |  |
| O5 | 已验证 | 已验证 | core outbox/tests/pipeline.rs: images_are_asked_for_first_and_each_is_sent_once；core/tests/outbox_hub.rs: a_picture_is_sent_once_although_its_answer_is_lost_or_several_windows_show_it；core/tests/outbox_equivalence.rs；两台真机，两个方向，图像都送到 | Windows：丢回答与图像去重没有在 Windows 上单独试（平台无关的代码） |
| O6 | 已验证 | 已验证 | core/tests/outbox_hub.rs: the_hub_checks_l4_again_and_what_it_cannot_take_yet_does_not_hold_up_the_rest；core outbox/tests: a_rejected_record_does_not_hold_up_the_others、records_without_a_conclusion_stay_and_are_sent_again_later、rejected_records_leave_only_metadata_and_only_the_latest_are_kept；Windows 真机：`core` 的全部测试连真实的 Hub 通过（12-27，单元 567 项，集成 113 项）；Hub 的规则较旧时界面写明要更新 Hub，换上新的 Hub 后 3 秒内全部补传（两台进程实测，12-27） | 比 Swift 多一条说明：旧的 Hub 收不下时，设备页与菜单写明原因 |
| O7 | 已验证 | 已验证 | core outbox/tests: failures_back_off_up_to_a_limit_and_a_success_starts_over、a_record_waits_as_long_as_the_hub_suggests_but_never_without_end；core/src/node/mod.rs watch_hub（连上后立即重试）；两台真机：断开后隔 0、1、3、5、11、28 秒重试 | 另外遵守 Hub 给的 Retry-After（有意差异） |
| O8 | 已验证 | 已验证 | core outbox/tests: an_image_the_hub_lost_is_sent_again_at_once_but_not_forever、an_image_that_cannot_be_delivered_is_left_out_and_everything_else_arrives；Windows 真机：`core` 的全部测试连真实的 Hub 通过（12-27，单元 567 项，集成 113 项） | 用的是假 Hub（Swift 的 HubIngestFaultTests 也是）；真实 Hub 丢图的情形没有试过 |
| O9 | 已验证 | 已验证 | E23；core/src/node/tests.rs: what_is_recorded_without_the_hub_is_delivered_later；两台真机：断开一分钟后全部补传，序号 1–104 没有空洞，缺口 0；反方向（Hub 在 Windows）也补齐，发件箱空 |  |
| O10 | 已验证 | 已验证 | core outbox/tests: nothing_from_an_erased_range_is_sent_or_kept_although_uploads_are_under_way、an_erase_waits_for_the_hub_across_a_restart_goes_first_and_leaves_other_devices_alone、deleting_a_time_range_covers_the_outboxes_not_in_use；E23（离线删除）；Windows 真机：`core` 的全部测试连真实的 Hub 通过（12-27，单元 567 项，集成 113 项） |  |
| O11 | 已验证 | 已验证 | core/tests/outbox_hub.rs: an_erase_on_one_node_covers_what_another_recorded_while_it_was_away（两个 Node，这次补上）、an_erase_made_on_the_hub_reaches_what_a_device_still_holds；core outbox/tests: a_tombstone_is_acknowledged_only_after_the_device_deleted_its_copies、an_idle_uploader_asks_for_tombstones_and_starts_at_once_for_new_records；core/src/node/tests.rs: what_is_recorded_reaches_the_hub_and_can_be_deleted_everywhere（原始缓冲）；Windows 真机：`core` 的全部测试连真实的 Hub 通过（12-27，单元 567 项，集成 113 项） |  |
| O12 | 已验证 | 已验证 | core outbox/tests/set_aside；core/tests/outbox_hub.rs: a_revoked_device_stops_and_after_pairing_again_recovers_what_was_left、moving_to_another_hub_takes_only_what_the_user_agreed_to；core/src/service/devices.rs；ui settings/pages/devices.test.tsx（the records that were set aside，4 项） |  |
| O13 | 已验证 | 已验证 | core outbox/tests: stopping_abandons_the_request_and_keeps_what_was_not_concluded；core/tests/outbox_hub.rs: everything_arrives_once_although_a_response_is_lost_and_the_hub_is_killed_at_work、a_paired_device_uploads_and_goes_on_after_the_hub_restarts；ui/e2e-node/recovery.spec.ts（Windows 上的真 Node 端到端 7/7） |  |

## 2.9 连接、认证与配对

| 编号 | macOS | Windows | 依据 | 说明与还缺的 |
|---|---|---|---|---|
| H1 | 已验证 | 已验证 | core/tests/hub_tls.rs（TLS 1.3、固定指纹、拒绝别的证书）；core/tests/hub_client.rs；Windows：命名管道 15 分钟，TLS 见 ui/e2e-node/devices.spec.ts（Windows 上的真 Node 端到端 7/7）与两台真机 |  |
| H2 | 已验证 | 已验证 | core/src/hub/keys.rs: reads_what_the_swift_app_stored、writes_what_the_swift_app_reads；core/tests/hub_client.rs: a_token_is_renewed_before_it_expires；Windows：凭据管理器的真机测试，安装后的应用用它登录 | Windows：续期没有在真机上等到过（平台无关的代码） |
| H3 | 已验证 | 已验证 | core/tests/hub_integration.rs: the_local_device_registers_itself_and_gets_a_missing_role_without_a_new_identity；core/tests/outbox_hub.rs: an_outbox_goes_on_in_a_new_stream_when_the_device_got_a_new_identity；Windows 真机：`core` 的全部测试连真实的 Hub 通过（12-27，单元 567 项，集成 113 项） |  |
| H4 | 有意不同 | 有意不同 | core/src/hub/permits.rs（TOTAL 4、STREAMS 3、IMAGES 2，按优先级）；core/tests/hub_client.rs | 并发上限按 Hub 对每台设备的限制重新分配，并让界面的请求先于后台的（代码注释写了理由）；超时、取消与大小上限和 Swift 相同 |
| H5 | 已验证 | 已验证 | core/tests/hub_client.rs；ui/e2e-node/recovery.spec.ts: the hub crashes: it is started again, and nothing recorded is lost（macOS 与 Windows）；两台真机：断开一分钟后自动恢复 |  |
| H6 | 已验证 | 已验证 | core/src/hub/monitor.rs: retries_back_off_and_a_connection_is_confirmed_every_half_minute、a_change_of_network_is_checked_at_once_and_starts_the_delays_over、states_the_user_must_resolve_are_checked_rarely；core/tests/hub_integration.rs: the_monitor_tells_revoked_unreachable_and_replaced_hubs_apart；Windows 真机：`core` 的全部测试连真实的 Hub 通过（12-27，单元 567 项，集成 113 项） |  |
| H7 | 已验证 | 已验证 | core/src/hub/client.rs:116、versions_are_compatible_when_each_side_accepts_the_other、an_incompatible_hub_is_stopped_and_not_restarted；ui settings/shared/issue-text.test.ts、devices.test.tsx: says when the versions do not fit, which pairing again would not solve；Windows 真机：`core` 的全部测试连真实的 Hub 通过（12-27，单元 567 项，集成 113 项）；Windows 真机：监管的 24 项单元测试通过，由测试程序自己冒充 Hub（12-27） | 写明该更新哪一边。本机的 Hub 与应用在同一个包里，不分哪一边。用假 Hub 验证 |
| H8 | 已验证 | 已验证 | core/src/hub: matches_the_vector_shared_with_the_hub、codes_are_read_as_people_type_them、accepts_addresses_as_people_type_them；core/tests/hub_join.rs: a_device_asks_is_approved_enters_the_code_and_works_until_it_is_revoked；ui/e2e-node/devices.spec.ts（macOS；Windows 上的真 Node 端到端 7/7）；两台真机，两个方向 |  |
| H9 | 已验证 | 已验证 | core/src/hub/pairing/join.rs；core/tests/hub_join.rs；ui src/components/join/join.test.tsx；Windows 真机：`core` 的全部测试连真实的 Hub 通过（12-27，单元 567 项，集成 113 项） |  |
| H10 | 已验证 | 已验证 | core/src/hub/pairing/requests.rs（3 项；1.5/2/8 秒与 Swift 相同）；ui windows/pairing/pairing-window.test.tsx、settings/pages/devices.test.tsx；ui/e2e-node/devices.spec.ts（macOS；Windows 上的真 Node 端到端 7/7） |  |
| H11 | 已验证 | 已验证 | core/src/hub/ready_sync/network_access.rs: the_hub_is_told_where_to_listen、new_devices_are_told_an_address_they_can_type、a_changed_setting_is_applied_again_until_the_address_can_be_used；core/tests/ready_sync.rs: a_busy_port_is_tried_again；ui settings/pages/devices.test.tsx；ui/e2e-node/devices.spec.ts（macOS；Windows 上的真 Node 端到端 7/7）；反方向的两台真机（Hub 在 Windows） | 本应用不管理 Hub 时，Swift 显示停用的开关，新版不显示这一节 |
| H12 | 已验证 | 已验证 | core/src/hub/remote.rs 的测试（a_paired_hub_is_remembered_whether_or_not_it_is_in_use 等）；core/src/service/devices.rs switch_hub；ui settings/pages/devices.test.tsx: switches to the own hub and back without pairing again；ui/e2e-node/devices.spec.ts；Windows 真机：`core` 的全部测试连真实的 Hub 通过（12-27，单元 567 项，集成 113 项）；Windows 真机 `e2e-node` 的 devices.spec.ts 两项都通过（12-27） |  |

## 2.10 本机 Hub 的监管与接管

| 编号 | macOS | Windows | 依据 | 说明与还缺的 |
|---|---|---|---|---|
| M1 | 已验证 | 已验证 | core/tests/supervisor.rs: a_ready_hub_is_announced_with_its_process_and_quits_with_the_supervisor、a_hub_that_never_answers_is_replaced、a_swift_installation_is_adopted_and_survives_a_crash；Windows：安装后的应用与端到端每次都由它启动（Windows 上的真 Node 端到端 7/7）；core/src/hub/supervisor/tests.rs：an_adoption_ends_with_the_application | 接管进程随应用结束（§4.1） |
| M2 | 已验证 | 已验证 | core/src/hub/supervisor/tests.rs: restarts_back_off_until_the_hub_has_been_stable；core/tests/supervisor.rs: a_hub_comes_back_after_a_crash_and_quits_gracefully；ui/e2e-node/recovery.spec.ts（macOS；Windows 上的真 Node 端到端 7/7） |  |
| M3 | 已验证 | 已验证 | core/src/hub/supervisor/tests.rs: an_upgrade_may_take_longer_than_a_start、an_upgrade_that_stalls_or_fails_is_given_up_after_a_few_attempts、progress_left_by_another_process_does_not_count、an_upgrade_in_another_hub_is_waited_for；真实的 Hub 与完整的 Node（合成的第 5 版数据库，144 万个内容块、333 MB）：升级到 40% 与 70% 时各强行结束 Hub 一次，两次都从头再来并完成，界面一直显示百分比，数据核对无误；macOS 与 Windows 真机的结果逐项相同（12-27）。只做到 40% 就被结束的库，全部表的内容与结构与升级之前相同 | 停住 3 分钟、3 次后停下由冒充的 Hub 验证（Swift 也是） |
| M4 | 已验证 | 已验证 | core/src/hub/supervisor/tests.rs: a_missing_program_is_reported_at_once、the_hub_does_not_start_unless_its_data_is_in_order、a_database_opened_by_another_program_is_retried_then_reported、an_incompatible_hub_is_stopped_and_not_restarted、a_rejected_configuration_is_tried_twice、the_interface_sees_every_phase；ui settings/shared/issue-text.ts；Windows 真机：监管的 24 项单元测试通过，由测试程序自己冒充 Hub（12-27） | 另一个 Amai 占着数据时先等至多 30 秒再报告 |
| M5 | 已验证 | 不适用 | core/src/hub/supervisor/tests.rs: data_from_an_old_version_is_reported_and_left_untouched；core/src/node/tests.rs: data_of_an_older_version_stops_recording、only_a_hub_with_nowhere_to_put_the_records_stops_the_capture；legacy_data_is_the_only_issue_and_points_to_the_downloads |  |
| M6 | 已验证 | 已验证 | core/tests/supervisor.rs: a_hub_that_ignores_the_request_is_killed_after_the_grace_period、an_urgent_stop_does_not_wait_and_the_hub_returns_if_the_application_survives；app/src/lifecycle.rs；core/src/node/mod.rs terminate_now；正常退出后没有残留进程：verify-instance.mjs（macOS 与 Windows，0.4 秒）；app/src/lifecycle.rs：a_node_that_hangs_does_not_keep_the_app_open、the_core_has_time_to_end_a_hub_that_does_not_quit（外壳等满 30 秒，长于核心的 25 秒，到时仍发出关闭请求）；Windows 真机：监管的 24 项单元测试通过，由测试程序自己冒充 Hub（12-27） | 真实的注销与关机没有试过 |
| M7 | 已验证 | 已验证 | core/tests/supervisor.rs: a_hub_left_by_a_crashed_application_makes_way；core/src/hub/supervisor/tests.rs: a_hub_of_someone_else_is_left_alone、a_process_that_is_not_the_listening_hub_is_never_signalled；Windows 真机：监管的 24 项单元测试通过，由测试程序自己冒充 Hub（12-27）；core/tests/supervisor.rs 在 Windows 上通过 5 项 | Windows 上应用结束时 Hub 跟着退出，不会留下；只有转发程序启动的那一个要请它退出 |
| M8 | 已验证 | 已验证 | core/tests/supervisor.rs: an_on_demand_hub_makes_way；mcp/tests/forward_hub.rs: an_agent_reaches_the_hub_whether_or_not_the_application_runs；Windows 真机：`core` 的全部测试连真实的 Hub 通过（12-27，单元 567 项，集成 113 项）；mcp/tests/forward_hub.rs 在 Windows 上通过 |  |
| M9 | 已验证 | 已验证 | core/src/hub/ready_sync.rs（5 项） |  |
| M10 | 已验证 | 已验证 | core/src/hub/supervisor: a_large_log_is_set_aside_once |  |

## 2.11 配置与偏好

| 编号 | macOS | Windows | 依据 | 说明与还缺的 |
|---|---|---|---|---|
| C1 | 已验证 | 已验证 | core/src/config/tests.rs: a_file_from_the_installed_version_is_understood、saving_the_hot_key_changes_nothing_else、missing_and_unknown_keys_use_the_defaults_without_a_warning、saving_the_hot_key_works_without_an_assistant_section |  |
| C2 | 已验证 | 已验证 | core/src/config/tests.rs: values_are_accepted_up_to_their_limits（这次补上，逐项边界值）、one_bad_value_does_not_discard_the_rest、whole_numbers_may_be_written_as_decimals、the_memory_directory_must_not_depend_on_the_current_directory | 界限与 Swift 相同，换回 Swift 版时不会拒绝新版写的值。保留天数与回填归 Hub，Node 不再读取；认不出的 trigger 也按缺省处理，另外会说明（Swift 不说） |
| C3 | 已验证 | 已验证 | core/src/node/tests.rs: a_setting_changed_elsewhere_is_followed_within_seconds（真实的 Hub，这次补上）；core/src/node/changes.rs: every_subscriber_gets_the_changes_from_a_single_stream、an_interrupted_stream_resumes_from_the_last_cursor、a_rejected_cursor_starts_over；ui changes.test.ts、general.test.tsx: changes made elsewhere appear, except where the user is editing；Windows 真机：`core` 的全部测试连真实的 Hub 通过（12-27，单元 567 项，集成 113 项） | 收到变更 0.3 秒后重读，另外每 60 秒重读一次（Swift 每 10 秒）；模型服务能不能用不在变更里，最晚 60 秒后知道（core/src/node/upkeep.rs） |
| C4 | 有意不同 | 有意不同 | ui/src/lib/hub-settings.ts updateHubSettings（冲突时重读一次再写）；ui general.test.tsx: the memory language goes back when it was not saved、the memory language is saved on the Hub, also when it was just changed elsewhere；model.test.tsx: a conflict with a change made elsewhere is resolved without asking the user、keeps what was entered when it cannot be saved、goes back when the change is not saved；assistant.test.tsx: nothing new becomes readable when the model could not be saved | 理由见清单 §4.1 |
| C5 | 已验证 | 已验证 | core/src/hub/ready_sync/assistant_grants.rs: the_initial_access_only_applies_where_none_was_set；core/tests/ready_sync.rs: a_hub_that_becomes_ready_is_brought_up_to_date；Windows 真机：`core` 的全部测试连真实的 Hub 通过（12-27，单元 567 项，集成 113 项） |  |
| C6 | 已验证 | 已验证 | core/src/preferences.rs: images_are_not_stored_until_a_hub_allows_it |  |
| C7 | 已验证 | 已实现未验证 | ui/src/windows/settings/settings-window.test.tsx: opens on the page shown last, however it was reached、the menu opens it where it was: it does not say which page（修好了：菜单里的「设置…」原来总是回到「通用」，b4480f30）；core/src/node/tests.rs: the_users_choice_survives_a_restart；core/src/node/mod.rs panel_options、save_panel_options；面板的位置 app/src/panel/{macos,windows}.rs；verify-instance.mjs：重新打开后仍是暂停（macOS 与 Windows）；macOS 真机：重新启动后仍是暂停、面板仍是固定（verify-instance.mjs，7cb62d97）；换应用之后面板的大小沿用（verify-takeover.mjs） | 上次的设置页不接管 Swift 版的（§4.1） |
| C8 | 已验证 | 已验证 | core/src/hub/location.rs（4 项）；core/src/instance.rs: an_explicit_root_overrides_the_instance；mcp/tests/forward_hub.rs；Windows 真机：`core` 的全部测试连真实的 Hub 通过（12-27，单元 567 项，集成 113 项）；mcp/tests/forward_hub.rs 在 Windows 上通过 | AMAI_SUPPORT_DIR 在 Swift 里只移动 Hub 的位置，新版移动整个数据目录（与清单的文字一致） |
| C9 | 已验证 | 已验证 | core/tests/ready_sync.rs: a_hub_that_becomes_ready_is_brought_up_to_date（五步齐全，Hub 重启后监听恢复）、a_busy_port_is_tried_again；core/src/hub/ready_sync.rs: every_step_starts_over_when_the_hub_comes_back、a_failing_step_is_retried_with_growing_delays_until_it_succeeds；Windows 真机：`core` 的全部测试连真实的 Hub 通过（12-27，单元 567 项，集成 113 项） | Windows 没有旧版的凭据要交出 |

## 2.12 助手

| 编号 | macOS | Windows | 依据 | 说明与还缺的 |
|---|---|---|---|---|
| A1 | 已实现未验证 | 已实现未验证 | core/src/perception/live/target.rs：amai_itself_never_becomes_the_target、starting_while_amai_is_in_front_waits_for_the_next_app；外壳检查"the focus is read before the panel appears"（两个平台）；Windows 真机 win_system_desktop：a_selection_stays_readable_after_the_app_left_the_front | macOS 检查时屏幕锁着、也没有辅助功能权限，没有对着真实应用按过一次快捷键；Windows 上两半各自在真机上通过（外壳接的是假的核心，读选区的是平台代码），真实的外壳与真实的核心还没有连起来按过一次快捷键 |
| A2 | 已验证 | 已验证 | core/src/perception/live/tests/focus.rs、privacy.rs；platform/src/macos/selection.rs password_fields_are_never_asked_for_their_text；Windows 真机 win_system_desktop：secure_input_follows_the_focus、a_hung_app_still_has_a_title |  |
| A3 | 已实现未验证 | 已验证 | platform/src/macos/selection.rs 的单元测试（假的辅助功能树）；Windows 真机：win_system_desktop the_selection_is_read_where_the_focus_is，另用产品代码读过 Chrome、Electron 45、Firefox 162 与 WebView2 的页面（段落、输入框、contenteditable、iframe、shadow DOM、反向选择、密码框）以及 WinForms、WPF；platform/src/windows/web_selection.rs 的单元测试（位置取自真实的浏览器）；同一个测试页在 Windows 真机的 Chrome 与 Edge 里前台、后台都读对，剪贴板没有动（12-27） | macOS 没有辅助功能权限，原生输入框、浏览器网页、Electron 应用都没有跨进程读过。Windows 上浏览器把分开画的几段接成一个词的情形已按画的位置补上空格或换行；画出来没有空隙的两块仍会接在一起，3,000 个标签的选区要 93 毫秒，最长约 490 毫秒（上限 900） |
| A4 | 已实现未验证 | 有意不同 | platform/src/macos/clipboard.rs 的单元测试；platform/src/windows/clipboard.rs 的真机测试（WM_COPY）；platform/src/macos/clipboard.rs：contents_that_cannot_be_restored_are_not_touched（含通用剪贴板） |  |
| A5 | 已验证 | 已验证 | core/src/perception/live/tests/text.rs、screen.rs、privacy.rs | Windows 的识别没有置信度，不按 0.3 丢行（§4） |
| A6 | 有意不同 | 有意不同 | core/src/perception/live/recent.rs；live/tests/recent.rs、background.rs | 去掉了切换应用 1.5 秒后的额外截图（已知差异）；至多 5 个、5 分钟、相近的合并、1,200 字、暂停与删除时清空都相同并有测试 |
| A7 | 未开始 | 未开始 |  |  |
| A8 | 已实现未验证 | 已验证 | core/src/node/assistant.rs：a_blocked_screen_is_reported_and_not_sent、a_checked_screenshot_is_attached_only_when_asked_for、a_secret_on_the_screenshot_is_blacked_out_or_the_screenshot_is_withheld；service/assistant.rs panel_options_change_one_at_a_time_and_are_remembered；seal_egress a_recognition_that_takes_too_long_is_not_waited_for；Windows 真机 win_screen_desktop：a_single_window_is_captured_without_what_covers_it、excluded_windows_never_reach_the_image | macOS 的合成窗口截图没有在真机上做（显示器休眠、屏幕锁着，mac_screen_live 只跑了 1 项） |
| A9 | 已实现未验证 | 有意不同 | platform/src/macos/selection.rs：only_chromium_is_switched_on、web_engines_are_told_apart_by_their_frameworks；Windows 经 IAccessible2 预先打开（WebView2 实测 7.2 ms） | macOS 没有在 Chrome 与 VS Code 上确认；Windows 其实做了预热，清单 §4 写的"不做"已过时 |
| A10 | 已实现未验证 | 有意不同 | core/src/config/hot_key.rs；core/src/node/settings.rs the_hot_key_is_registered_after_onboarding_and_survives_a_restart；app/src/hot_key.rs；外壳检查：注册、打开与关闭、被别的应用占用时说明、换一个后恢复（两个平台） | macOS 的按下是直接送给处理函数的，没有真的按过；Windows 是四种预设（理由在 config/hot_key.rs 的注释），真机上真的按过 |
| A11 | 已实现未验证 | 已实现未验证 | app/src/panel/{macos,windows}.rs；外壳检查 problems_of_panel（不激活、浮在上面、能进全屏空间、固定深色） | macOS：锁屏时查不了键盘焦点，全屏应用里没有试，也没有系统为浅色、深色的两张截图。Windows：面板按设计会到前台、收起时把前台还回去（§4），全屏应用里没有试 |
| A12 | 已实现未验证 | 已实现未验证 | e2e/assistant.spec.ts "closes with Escape and with its button when pinned / not pinned"；Windows 真机：离开约 0.4 秒后关闭、固定后不关、再按快捷键关闭、前台还给原来的应用 | "焦点在 Amai 的其他窗口时不关"两个平台都只有代码（app/src/panel.rs:79 的 system::has_focus），没有检查；macOS 锁屏时试不了失去焦点 |
| A13 | 已实现未验证 | 已实现未验证 | app/src/placement.rs 的单元测试；外壳检查 "the panel comes back where it was"（两个平台） | 双屏、多个桌面、拔掉外接屏没有在真机上试 |
| A14 | 未开始 | 未开始 |  |  |
| A15 | 未开始 | 未开始 |  |  |
| A16 | 已实现未验证 | 已验证 | e2e/assistant.spec.ts："the input grows with the text up to six lines, then scrolls"、"a word is chosen in the input method without sending anything"；assistant-window.test "Return that confirms a word of the input method does not send"；Windows 真机：中文、日文输入法 13 项通过 | macOS 的中文、日文输入法没有在 WKWebView 里试过 |
| A17 | 未开始 | 未开始 |  |  |
| A18 | 未开始 | 未开始 |  |  |
| A19 | 未开始 | 未开始 |  |  |
| A20 | 未开始 | 未开始 |  |  |
| A21 | 未开始 | 未开始 |  |  |
| A22 | 未开始 | 未开始 |  |  |
| A23 | 已验证 | 已验证 | e2e/assistant.spec.ts "the memories an answer used open in the main window"；assistant-window.test "lists the memories it used, and opens them in the main window"；core/src/service/assistant.rs sources_open_in_the_main_window | 多于 8 条时可以展开全部 |
| A24 | 有意不同 | 有意不同 | answer.test；blocks.test；e2e/assistant.spec.ts "formulas are set with the fonts of the app; nothing is loaded from elsewhere" | 列表按列表排、公式排版（已知差异），其余相同 |
| A25 | 未开始 | 未开始 |  |  |
| A26 | 未开始 | 未开始 |  |  |
| A27 | 未开始 | 未开始 |  |  |
| A28 | 未开始 | 未开始 |  |  |
| A29 | 未开始 | 未开始 |  |  |
| A30 | 未开始 | 未开始 |  |  |

## 2.13 界面：主窗口与通用交互

| 编号 | macOS | Windows | 依据 | 说明与还缺的 |
|---|---|---|---|---|
| W1 | 已验证 | 已验证 | main-window.test.tsx opens on memories and switches pages…；e2e/activity after another page the day is where it was left、memories another page and back…、screen-history leaving the page and coming back finds it as it was；外壳检查：菜单打开主窗口 | 核对时补上了页面切换控件的悬停说明（a6f90218） |
| W2 | 已验证 | 已验证 | main-window.test.tsx keeps the search text of each page…、emptying the search box goes back to browsing without pressing return；components.test.tsx search field；e2e/activity every search starts at its first result | 逐字删空不会立即回到浏览（只有 ✕ 与 Esc 会），已修好（a6f90218） |
| W3 | 已验证 | 已验证 | 真窗口：外壳检查 the main window has its default size（1100×720）、cannot get smaller than its minimum（760×520），两个平台；e2e/appearance.spec.ts 六种外观（三种语言、深浅色、两个平台的样式、1180×780 与 760×520）；e2e/memories two columns become one |  |
| W4 | 已验证 | 已验证 | activity-page.test.tsx open with a click, close with another, with Escape and with the button；components.test.tsx inspector；e2e/screen-history the inspector is resized by dragging, within its limits… | 拖回最右边不会收起，已修好（16a10d86）。没有收起动画，途中选了另一条的情况不会出现 |
| W5 | 已验证 | 已验证 | lib/list-navigation.test.tsx；record-layout.test.ts arrow keys；e2e/activity、memories、people、screen-history 的 the arrow keys … |  |
| W6 | 已验证 | 已验证 | activity-page.test.tsx lead to the evidence…、opens at the day another window asks for…、explains when a result was deleted…；memories-page.test.tsx arriving from elsewhere；screen-page.test.tsx arriving from another page；person-inspector.test.tsx a person who is merged into another one…；e2e/activity evidence leads from a memory to its activity…（新加） |  |
| W7 | 已验证 | 已验证 | observation-image.test.tsx；lib/content.test.tsx images；e2e/screen-history every reason why there is no picture is told apart…（新加）、the picture opens large and closes again、scrolling through a thousand records keeps the page small；四档高度与 Swift 相同（lib/images.ts） | 不按 240 张计数：页面里只有看得见的几张图，解码后的图像由网页视图管理（observation-image.tsx 开头有说明）；删除之后换地址，旧图不再显示 |
| W8 | 已验证 | 已验证 | lib/content.test.tsx names are taken from the identifier until the Node answers；真机：platform/tests/mac_system_live.rs installed_apps_have_a_name_and_an_icon…（访达与没装的）；platform/src/windows/apps.rs a_system_program_has_a_name_and_an_icon、unknown_apps_are_not_installed、a_program_that_ran_is_found_wherever_it_is |  |
| W9 | 已验证 | 已验证 | main-window.test.tsx while the hub of this device cannot be used, the whole window says why（新加）；memories-page、screen-page、activity-page.test.tsx 的失败与空；e2e-node/recovery.spec.ts（真的 Hub 中途没了）、recording.spec.ts（空数据库）；main/hub-standstill.tsx：远程的 Hub 需要重新配对、证书变了、版本不兼容时，整个窗口说明原因并给出按钮（12-27） | 新版各页只说"暂时连不上…会自动恢复"，v0.2 没迁移、Hub 起不来、正在升级数据库时整个窗口都没有说明，已补上（a6f90218） |
| W10 | 已验证 | 已验证 | activity-page、memory-inspector、memory-editor、person-editor、merge-picker、erase-dialog.test.tsx 里失败与确认的各项；components.test.tsx confirmation stays open while it is running…；settings/pages/model.test.tsx（版本冲突） |  |
| W11 | 已验证 | 已验证 | lib/changes.test.ts；screen-page.test.tsx coming back to the page（假时钟）；activity-page.test.tsx keep their place while the day changes underneath；e2e-node/recording.spec.ts 第一条记录自己出现 | 用 Hub 的变更订阅代替每 60 秒重读（清单允许）；屏幕记录页的规则与 Swift 相同 |

## 2.14 界面：活动页

| 编号 | macOS | Windows | 依据 | 说明与还缺的 |
|---|---|---|---|---|
| Y1 | 已验证 | 已验证 | activity-page.test「moves between days with the buttons, the keyboard and the calendar, but not past today」「follows midnight without leaving the day that is being read」; list-navigation.test（光标在文字里时 ⌘← 归文字框）; format.test（不是今年时带年份）; e2e/activity「today opens at its latest activity, another day at its top」 | 日历里 Esc 与点外面关闭，方向键可以选日子 |
| Y2 | 已验证 | 已验证 | activity-page.test「shows the summary of the day first, then idle spans, protected activities and notes」「lists the activities of today oldest first…」「keeps the previous day, out of reach, until the next one has been read」; e2e/activity「today opens at its latest activity…」「after a search the day is where it was left」 | 换天时先把原来那天变暗、不可操作，读到新的一天再换上（Swift 是先清空） |
| Y3 | 已验证 | 已验证 | activity/timeline.tsx; e2e/activity「the thumbnails make room for the text in a narrow window」「a busy day only fetches the pictures…」; e2e/appearance 的宽窄与明暗截图 | 缩略图的门槛 624 px 是滚动区的宽度，减去两侧边距正好是 560 |
| Y4 | 已验证 | 已验证 | statistics.test（3 项：只算一次、满 1 分钟才说明、10 分钟或较短一条的一半）; activity-page.test「list what else was going on at the same time」 |  |
| Y5 | 已验证 | 已验证 | day-status.test（6 项）; activity-page.test 的「a day without activities」3 项（暂停、还没有整理完、没有开启、这一天没有、今天还没有，与到屏幕记录的入口） |  |
| Y6 | 已验证 | 已验证 | activity-page.test 的「the details」6 项; e2e/activity「evidence leads from a memory to its activity and screen record」 | 放大的截图取 1440 像素（Swift 720） |
| Y7 | 已验证 | 已验证 | activity-page.test 的「editing an activity」4 项与「deleting」; e2e/activity「an activity is edited from the keyboard…」; e2e-node/library「an activity is changed, classified and deleted」（真 Hub，重启后仍在；Windows 上用 Edge 也通过） | 只写改过的字段，自动流程同时改的别的字段不会被盖掉；删除失败留在对话框里说明。集成测试是这次补的 |
| Y8 | 已验证 | 已验证 | activity-page.test 的「privacy and categories」3 项; e2e-node/library「an activity is changed, classified and deleted」 |  |
| Y9 | 已验证 | 已验证 | activity-page.test 的「notes」3 项; e2e-node/library「memories, people and notes are written, changed, erased and exported」（重启后仍在） |  |
| Y10 | 已验证 | 已验证 | activity-page.test 的「searching」5 项与「the menu」2 项; e2e/activity「after a search the day is where it was left」「every search starts at its first result」 | 搜索按 50 条分页，可以一直加载到底（Swift 只取前 100 条） |

## 2.15 界面：记忆页

| 编号 | macOS | Windows | 依据 | 说明与还缺的 |
|---|---|---|---|---|
| G1 | 已验证 | 已验证 | memories-page.test「empty categories say what will appear there and offer to write something」「another category starts folded and without the detail…」「the category that is already shown stays as it is」「an unknown category falls back to the general one」 | 记忆多时分类标题下写「N 条记忆 · 最近更新于 …」，与 Swift 的「N 条 · …」措辞不同 |
| G2 | 已验证 | 已验证 | memories-page.test「opens on what is generally known…」「work goes by project…」「goals keep what was completed below…」「lists mark the levels…」; e2e/appearance 的 memories 截图（两种宽度、明暗、两个平台的样式） |  |
| G3 | 已验证 | 已验证 | organizer.test 的「sections」3 项与标签表（三种语言的小节名与 Swift MemorySchema 逐一相同） |  |
| G4 | 已验证 | 已验证 | organizer.test 的「finance entries」; memories-page.test「finance starts with what there is now, and adds nothing up」 |  |
| G5 | 已验证 | 已验证 | memories-page.test「long categories are read page by page」「a memory in the folded part of a project unfolds it when it is opened」; people-section.test「are all read, however many pages they take」; e2e/memories「two thousand memories are read, unfolded and scrolled without a hitch」 | 这次修好一个缺陷：社交的记忆超过两页时可能一直停在读取中（a5f8dfdd）。2,000 条全部展开后滚动，WebKit 每帧中位数 14 ms、最长 16 ms，Chromium 16.7 / 19 ms。社交每页读 500 条，其余 200 条 |
| G6 | 已验证 | 已验证 | memories-page.test「goals keep what was completed below… what was retired folded away」「opens on what is generally known, … the notes」; memory-inspector.test「retiring takes it out of the list and keeps it, and its history, below」 |  |
| G7 | 已验证 | 已验证 | memories-page.test 的「searching」4 项; organizer.test「search results start with the current category…」 |  |
| G8 | 已验证 | 已验证 | memory-inspector.test 的「what a memory shows」7 项; e2e/activity「evidence leads from a memory to its activity, and on to the screen record」 | 证据每 100 条一页，带日期与时间；读不到时可以重试 |
| G9 | 已验证 | 已验证 | memory-editor.test（11 项）; e2e-node/library「memories, people and notes are written, changed, erased and exported」（真 Hub：新建、修改、历史版本，重启后仍在；Windows 上用 Edge 也通过） | ⌘/Ctrl+Return 保存；点外面不关，写了一半的不会丢 |
| G10 | 已验证 | 已验证 | memory-inspector.test 的「changing a memory」5 项与「deleting a memory」3 项; e2e-node/library「a memory is confirmed, classified and retired」与删除（真 Hub，重启后仍在） | 集成测试是这次补的，macOS 上两种浏览器、Windows 上 Edge 都通过。删除失败留在对话框里说明 |
| G11 | 已实现未验证 | 已实现未验证 | core export/tests.rs（6 项）、service/export.rs（4 项）; export-dialog.test（6 项）; e2e-node/library 写出真实的 goals.md（macOS 与 Windows） | 缺真机：系统的文件夹对话框（app/src/dialogs）与「在访达/资源管理器中显示」（app/src/external）没有在真机上点过 |

## 2.16 界面：人物

| 编号 | macOS | Windows | 依据 | 说明与还缺的 |
|---|---|---|---|---|
| N1 | 已验证 | 已验证 | people-section.test 的「the people」3 项与「memories without a person」5 项; person-text.test（名片上的说明、同名、首字） | Hub 总能识别人物，所以 Swift 里"没有识别入口"时的那句说明不会出现 |
| N2 | 已验证 | 已验证 | person-inspector.test（12 项）; person-sections.test; e2e/people「closing a person finds the list where it was…」「escape goes back one step at a time」「the information stands beside the memories when there is room…」 | 一节超过 40 条先显示 30 条（Swift 全部列出）；打开的人不存在时在原处说明并给出返回按钮 |
| N3 | 已验证 | 已验证 | person-editor.test（9 项）、person-draft.test、person-errors.test（上限与各种拒绝）; e2e-node/library「people are described, linked, merged, separated and deleted」（真 Hub，重启后仍在；这次补的；Windows 上用 Edge 也通过） | 并入的旧档案的名称不能当别名去掉，会说明要撤销合并；信息可以写多行，最高四行 |
| N4 | 已验证 | 已验证 | related-people.test（4 项）; person-inspector.test「unlinks a memory after a confirmation…」; e2e-node/library「people are described, linked, merged, separated and deleted」（真 Hub，重启后仍在；这次补的；Windows 上用 Edge 也通过） |  |
| N5 | 已验证 | 已验证 | people-section.test 的「a suggestion to merge」5 项、merge-picker.test（4 项）; e2e-node/library「people are described, linked, merged, separated and deleted」（真 Hub，重启后仍在；这次补的；Windows 上用 Edge 也通过）（自己选另一份合并、撤销） | 名称用单选加一个「合并」按钮（Swift 是两个按钮）。确认与否决一条"建议"没有用真 Hub 走过：建议只有模型会提出，契约里没有别的办法写入；Hub 一侧由 Go 测试覆盖 |
| N6 | 已验证 | 已验证 | person-inspector.test「deletes the profile, not the memories…」; e2e-node/library「people are described, linked, merged, separated and deleted」（真 Hub，重启后仍在；这次补的；Windows 上用 Edge 也通过） |  |
| N7 | 已验证 | 已验证 | identify-people.test（12 项：先询问、取消、一小时时限、离开页面继续、每一种没有做完的说明、重试） | 结果留到用户看见为止 |

## 2.17 界面：屏幕记录与删除时间段

| 编号 | macOS | Windows | 依据 | 说明与还缺的 |
|---|---|---|---|---|
| Q1 | 已验证 | 已验证 | screen-page.test「the app filter offers the apps that were seen…」「a custom range is searched as soon as one end changes」「pressing return again looks again」; criteria.test（四种范围、填反时调换） | 第一条记录到了会自己显示出来，不用点刷新 |
| Q2 | 已验证 | 已验证 | screen-page.test「today opens newest first, grouped by hour, and a repeated screen is one record」「several days are grouped by date」; record-layout.test; e2e/screen-history「every reason why there is no picture is told apart…」; e2e/appearance 的 screen history 截图（六种样子） | 缩略图与列表行的高度固定，文字放不下时截断 |
| Q3 | 已验证 | 已验证 | screen-page.test「a search is submitted from the toolbar, marks its hits…」「nothing recorded and nothing found are told apart, and a miss offers a wider range」; e2e-node/recording「a new user records, finds, and erases…」（真 Hub；Windows 上用 Edge 也通过） |  |
| Q4 | 已验证 | 已验证 | screen-page.test 的「long lists」4 项（翻页期间一直有新记录写入，不重复不遗漏；失败时保留已有的）; e2e/screen-history「scrolling through a thousand records keeps the page small」 |  |
| Q5 | 已验证 | 已验证 | screen-page.test 的「one record」6 项; record-text.test（没有文字的各种原因、凭据数、截断、技术细节）; e2e/screen-history「the picture opens large and closes again」; e2e-node/recording「a new user records, finds, and erases…」（真 Hub；Windows 上用 Edge 也通过） | 技术细节里没有「原始画面」一项。只有控件树文字的记录，列表里有摘录而详情写"没有识别出文字"，文字在技术细节里：与 Swift 相同 |
| Q6 | 已验证 | 已验证 | screen-page.test「changing one block changes it wherever that text appears in the same window, and nowhere else」「the whole record, its app and its window title are set apart…」「a level that could not be saved is reported…」; e2e-node/recording「a new user records, finds, and erases…」（真 Hub；Windows 上用 Edge 也通过）（一行与整条写进真 Hub，这次补的） |  |
| Q7 | 已验证 | 已验证 | erase-dialog.test（8 项）、erase-range.test（4 项）; e2e/screen-history「erasing the last hour takes its records off the page」; e2e-node/recording「a new user records, finds, and erases…」（真 Hub；Windows 上用 Edge 也通过）（删掉之后重新启动也不会回来）; core 的发件箱与删除测试 | 条数来自 PreviewErase，总是准确数，没有"不少于 N 条"。活动页与记忆页随变更通知重读 |

## 2.18 界面：设置

| 编号 | macOS | Windows | 依据 | 说明与还缺的 |
|---|---|---|---|---|
| F1 | 已验证 | 已验证 | settings-window.test（记住上次的页、菜单与问题直接打开对应的页、连着另一台的 Hub 时只有模型/助手/隐私三页说明）; e2e/settings「fit their window: …」（六种样子）「can be used with the keyboard alone」「go straight to the other page when an action leads there」；Windows 上两个窗口里 Ctrl+, 可用（lib/settings-window.ts，12-27） |  |
| F2 | 已验证 | 已验证 | general.test（开始与暂停 4、登录时打开 5、语言 4、导出 3）; perception.test（采集设置、缓冲、权限 4、不记录的内容 3）; platform 的 login_item（macOS）与 app/src/login/windows.rs; e2e/settings |  |
| F3 | 已验证 | 已验证 | model.test（选择 11、测试连接 2、记忆生成 3、引导里 1）; e2e/models「the model page fits its window: …」「a model is set up with the keyboard alone」; e2e-node/settings（真 Hub，这次补的；Windows 上用 Edge 也通过）「a model service is tried and used…」（假的模型服务：没保存先测试，保存后才生效） |  |
| F4 | 已验证 | 已验证 | model/config.test（地址的判定，含 Hub 的 TestIsOnDeviceURL 全部例子，这次补的）; model.test「choosing」; e2e-node/settings（真 Hub，这次补的；Windows 上用 Edge 也通过）（局域网外的地址先问，取消后仍用原来的）; Hub TestEngine_cloudEnginesRunOnlyWhenConfirmed、TestScheduler_theCloudEngineIsAuthorizedOnlyWhenEnabledChosenAndConfirmed、TestImageAccess_CloudEngineNeedsTheSeparateImageGrant |  |
| F5 | 已验证 | 已验证 | model.test「API keys」4 项; e2e-node/settings（真 Hub，这次补的；Windows 上用 Edge 也通过）（保存后只显示掩码；Key 只在 Hub 的凭据里，日志、数据库与页面里都没有）; Hub query/model_accounts_test |  |
| F6 | 已实现未验证 | 已实现未验证 | model.test「ChatGPT plan」7 项（假的登录流：等待、超时、取消、退出、Hub 在另一台时的说明、套餐提示只出现一次） | 真的登录要用户本人操作，还没有做过。模型从列表里选，不能手填 |
| F7 | 已验证 | 已验证 | model.test「Claude Code」3+4 项（没安装、没登录、不是订阅登录、可以用；程序路径与模型标识）; Hub TestModelAccounts_DetectClaudeCode | 不显示"测试连接" |
| F8 | 已验证 | 已验证 | assistant.test「the embedding service」4 项; e2e-node/settings（真 Hub，这次补的；Windows 上用 Edge 也通过）（打开、远程地址先问、停用） |  |
| F9 | 未开始 | 未开始 |  |  |
| F10 | 未开始 | 未开始 |  |  |
| F11 | 有意不同 | 有意不同 | privacy.test「how long observations are kept」5、「the memory engine」3、「backups and storage」3; e2e-node/settings（真 Hub，这次补的；Windows 上用 Edge 也通过）「what is kept is counted, and kept for a limited time only after a confirmation」 | 图像的期限也可以在这一页改（Swift 只读），两种天数都限 1–3650，缩短前同样确认 |
| F12 | 已验证 | 已验证 | devices.test「letting other devices connect」8、「the paired devices」4; core ready_sync/network_access 4 项; e2e-node/devices 两项（真的两个 Node；第一项在 Windows 上用 Edge 也通过，第二项是这次补的）; platform 的 device（本机地址） | Hub 不归这个 Node 管时整段不出现（Swift 是停用的开关） |
| F13 | 已实现未验证 | 已验证 | pairing-window.test 12 项; approval.test; e2e/devices「the pairing window fits its window」; core hub/pairing/requests 3 项; Windows 真机：shell 的 pairing 10 项（不抢键盘、每个请求各一个窗口、关掉就不再弹出）；verify-pairing.mjs（bacaa1ec）：两份打好的应用真的配对，确认窗口由请求弹出、回答后关闭（22 项） | macOS 缺：正在别处打字时弹出，不抢焦点（检查时屏幕锁着）。Windows 只出现在当前的虚拟桌面（没有公开的接口） |
| F14 | 已验证 | 已验证 | status.test（约 17 项）; core node/status; e2e/settings 的截图；ui/e2e-node/settings.spec.ts：a value in the configuration file that cannot be used is named, with what may be written there（12-27） | 配置里不能用的值会写出允许的范围（Swift 只写是哪一项） |
| F15 | 已验证 | 已验证 | advanced.test（文件 3、旧数据 4、重新启动与引导）; core leftovers 5 项 |  |
| F16 | 已验证 | 已验证 | privacy.test「changing the access of an agent」（名称为空、有空格、重复；另一台设备上的 Agent；没有开放的类别的影响）; privacy/grants.test |  |
| F17 | 已验证 | 已验证 | join.test 约 20 项; devices.test（另一台的 Hub 3、连接的状态 5、地址 5、换下来的记录 5）; e2e/devices「another hub is joined from the dialog, left again and reconnected」; e2e-node/devices「a device finds the other hub at its new address, goes back to its own, and pairs again」（这次补的：配对、换地址、连不上的地址、改回自己的、接回去、被移除后重新配对、恢复）; core tests/hub_join 7 项；Windows 真机 `e2e-node` 的 devices.spec.ts 两项都通过（12-27） | 这次修好：重新配对之后、重启之前，正在运行的 Node 会用新身份把没送到的记录传上去，不经用户确认（Swift 版也这样） |

## 2.19 界面：首次使用引导

| 编号 | macOS | Windows | 依据 | 说明与还缺的 |
|---|---|---|---|---|
| E1 | 未开始 | 未开始 |  |  |
| E2 | 未开始 | 未开始 |  |  |
| E3 | 已实现未验证 | 不适用 | onboarding-window.test「permissions」3 项; core node/upkeep; platform permission | 真的授权要用户本人在系统设置里做，还没有做过。缺权限时每 2 秒读一次（Swift 0.7 秒），都有了之后每 30 秒 |
| E4 | 未开始 | 未开始 |  |  |

## 2.20 系统集成

| 编号 | macOS | Windows | 依据 | 说明与还缺的 |
|---|---|---|---|---|
| U1 | 已验证 | 已验证 | app/src/tray.rs、app/src/tray/macos.rs（三种样子，有新版本时 systemBlue，标题带 Dev，读屏软件读作"Amai — <状态>"）；Windows app/src/tray/windows.rs: shapes_keep_their_weight_at_every_size，真机截图；macOS 真机：外壳演示检查 tray（17 项，d85b2187）逐个状态核对图标、提示与读屏名称；Windows 真机：同一组检查（7 项） | Windows 上开发变体的实例名写在提示文字里（TrayIconBuilder::title 不起作用），最终的措辞只有单元测试 |
| U2 | 已验证 | 已验证 | app/src/tray/model.rs（8 项：a_healthy_menu_is_short、recording_can_be_paused_and_resumed、onboarding_leaves_only_continue_and_quit、problems_come_with_what_to_do_about_them、capture_failures_show_their_category_when_known、every_hub_state_has_a_message、data_from_an_old_version_blocks_recording、updates_are_offered_at_the_top_and_can_be_retried_after_a_failure）；app/src/menu.rs: labels_are_one_short_line；Windows 真机：三种语言的菜单截图、菜单开着时状态变化不会让它消失；macOS 真机：外壳演示检查 tray（d85b2187）：打开的菜单在状态变化时不消失、很长的说明完整显示；外壳演示检查"菜单里的选择没存下时有说明"（macOS，12-27） | 下载新版本期间显示"正在更新到 v…"，比 Swift 多一行；操作失败与选择没存下时弹出说明（§4.1） |
| U3 | 有意不同 | 有意不同 | core/src/node/status.rs: nothing_to_report_when_everything_works、a_startup_error_hides_everything_else、legacy_data_is_the_only_issue_and_points_to_the_downloads、issues_are_ordered_by_importance、a_missing_permission_offers_the_settings_and_a_relaunch、upgrading_the_database_does_not_offer_a_relaunch、a_remote_hub_points_to_the_devices_page、generation_problems_are_reported_only_while_it_is_enabled | 没有"设置没写到 Hub"这一种，理由见清单 §4.1；另外多一种：聊天快捷键被别的应用占用 |
| U4 | 已实现未验证 | 已实现未验证 | macOS platform/src/macos/login_item.rs: the_resulting_state_decides_success、a_command_line_program_never_registers、read_only_volumes_are_recognized；Windows app/src/login/windows.rs: the_registration_is_what_the_system_keeps；ui general.test.tsx: opening at login；Windows 真机：打开后重装、升级都还在；verify-instance.mjs：以 --background 启动时没有窗口，仍是暂停 | 缺：真机注销后重新登录 |
| U5 | 已验证 | 已验证 | core/src/update.rs: versions_compare_numerically、only_published_releases_with_a_numeric_tag_count、checks_shortly_after_launch_and_then_a_few_times_a_day；macOS app/src/update/macos.rs: the_feed_reads_only_successful_answers；Windows 真机：启动后自己发现新版本 | Windows 的正式构建问签过名的发布地址，开发构建与 macOS 问 GitHub；都不带用户数据 |
| U6 | 已实现未验证 | 已验证 | app/src/update.rs: an_update_is_prepared_before_the_app_winds_down、a_failed_download_leaves_the_app_running、an_installer_that_does_not_start_reopens_the_app、copies_that_cannot_update_themselves_point_to_the_downloads；core/src/update/homebrew.rs: only_a_copy_in_applications_with_a_caskroom_entry_is_managed、the_script_records_the_result_and_reopens_the_app、success_needs_exit_code_zero_and_a_new_enough_version、the_record_is_read_once_and_belongs_to_one_instance；Windows app/src/update/windows.rs: an_upgrade_failed_when_the_version_did_not_change，真机 0.5.0 → 0.5.1（含安装包被改过的情形） | macOS 缺：用 Homebrew 真的升级一次（脚本与 Swift 版相同）。Windows 用的是测试密钥与本机地址，没有正式的签名 |
| U7 | 已实现未验证 | 不适用 | core/src/node/tests.rs: a_permission_granted_while_running_takes_a_relaunch；core/src/node/status.rs: a_missing_permission_offers_the_settings_and_a_relaunch、permissions_keep_their_state；core/src/node/upkeep.rs（没有授权时每 2 秒看一次）；platform/src/macos | 缺：真机上每种权限组合各一遍 |
| U8 | 已验证 | 已实现未验证 | app/src/single_instance.rs: only_one_copy_holds_a_data_directory；core/src/instance.rs: instances_share_nothing；真机连续打开两次：verify-instance.mjs（macOS 与 Windows："only one copy is running"、"it is the first one"）、外壳检查 a second copy brings up the first one's window；macOS 真机：verify-instance.mjs --beside，两个变体的打包应用从头到尾同时运行，数据、快捷键与登录项互不影响（b08f5602） | Windows 缺：两个变体同时运行 |
| U9 | 已验证 | 已验证 | core/src/node/mod.rs stop（先停采集，再停发件箱，最后停 Hub）；core/src/node/tests.rs（停下之后数据目录没有人占着）；app/src/lifecycle.rs: the_node_stops_once_and_everyone_waits_for_it、a_node_that_hangs_does_not_keep_the_app_open；真机：退出后应用与 Hub 都不在了，用时 0.4 秒（verify-instance.mjs，macOS 与 Windows）；打包的应用里按"重新启动 Amai"：verify-instance.mjs（macOS 0.7 秒回来，退出 0.2 秒；Windows 1.3 秒、0.3–0.4 秒） | 重新启动后恢复"正在记录"只有单元与集成测试：真机检查全程暂停，不采集 |
| U10 | 已验证 | 已验证 | app/src/app.rs（ActivationPolicy::Accessory、没有窗口时不退出、RunEvent::Reopen）；外壳检查 the app stays out of the Dock；verify-instance.mjs：逐个关掉窗口后照常运行，再次打开时主窗口出现（macOS 与 Windows）；core/src/node/shell.rs show_main 回到「记忆」（与 showMain 相同） | Windows 上用户启动时直接打开主窗口，左键点图标也打开它（§4 的习惯） |

## 2.21 三种语言与无障碍

| 编号 | macOS | Windows | 依据 | 说明与还缺的 |
|---|---|---|---|---|
| L1 | 已验证 | 已验证 | i18n.test「catalogs」5、「wording on Windows」4; scripts/export-ui-strings.mjs --check（npm test 会跑）; 外壳 strings.rs「every_language_has_every_string_on_both_platforms」「arguments_are_inserted_once_and_verbatim」; app/bundle/macos/{zh-Hans,en,ja}.lproj/InfoPlist.strings 与 Swift 版相同; e2e/appearance、settings、devices、models、assistant 的六种样子（三种语言 × 平台 × 深浅色）; 两个系统上打包的应用各显示一遍三种语言（shell/run/verify-mac-release.txt、win-setup.txt） | 另外扫描了没有经过 t() 的文字：只有名称、语言自己的名字与记忆的小节名（与 Swift 相同） |
| L2 | 已验证 | 已验证 | core config/language 3 项（繁体不当作简体）、preferences「the_interface_language_follows_the_system_until_chosen」、node/settings「the_interface_language_follows_the_system_until_one_is_chosen」; general.test「languages」4; lib/preferences.test; e2e-node/library「the interface language is changed in the settings and kept」; 外壳的真机检查：窗口标题立即换、开着的菜单不消失、三种语言的菜单（shell/run/menu-*.png、win-three.txt）; platform mac_system_live「the_system_languages_are_not_the_one_chosen_in_the_app」（这次补的） | 这次修好：macOS 上选过语言再改回「跟随系统」、重新启动之后，仍然是之前选的那一种。「按 App 设置语言」只有 macOS 有 |
| L3 | 已验证 | 已验证 | format.test（三种语言的日期、时段、相对时间、大小、数量）; i18n.test「English follows the number」（这次补的：1 个与多个，12 条）; memories/labels、person-text、search-results 等处对 1 单独写; 外壳 strings.rs（1 minute ago、yesterday）；core/src/config/regional_format.rs 的单元测试；ui/e2e-node/library.spec.ts：the interface language is changed in the settings and kept, with the dates of the region（macOS 与 Windows 真机，12-27） | 日期与数字按系统的地区与 12/24 小时制写，文字用界面语言；固定用公历。Windows 读的是短时间格式，与任务栏的时钟一致 |
| J1 | 已验证 | 已验证 | e2e（只用键盘）：screen-history「a period is erased with the keyboard alone, and never by Return on its own」（这次补的，含 ⌘3 换页）、activity「the arrow keys walk through the day…」「an activity is edited from the keyboard…」「closing a dialog puts the focus back…」、memories「a memory is written, changed and deleted…」、people「a profile is created…」「two profiles are merged…」、settings 与引导各一、models 两项、devices「with the keyboard alone」两项、assistant「typing」与历史; accessibility「can be scrolled with the keyboard」（这次补的）; pairing-window.test（没有等着回车的按钮） | 这次修好：等级说明与「运行状态」页用键盘翻不动 |
| J2 | 已实现未验证 | 已实现未验证 | e2e/accessibility 8 项 × 两个内核（这次补的：axe 检查每个窗口、每一页与主要的对话框）; ESLint jsx-a11y; assistant-window.test（回答写完之前读屏不打断：log + aria-busy）; 大图以标题为名（observation-image.tsx:160）；accessibility.spec.ts 在浅色与深色里各查一遍对比度（12-27） | VoiceOver 与讲述人还没有听过一遍（要人来听）。悬停时的颜色 axe 不查 |
| J3 | 已验证 | 已验证 | styles/index.css 的 prefers-reduced-motion; e2e/settings「show dialogs without animation when the system asks for less motion」 | 属于改进 |

## 2.22 在原来的位置接管 Swift 版的数据

| 编号 | macOS | Windows | 依据 | 说明与还缺的 |
|---|---|---|---|---|
| Z1 | 已验证 | 已验证 | core/src/instance.rs: installed_instances_keep_every_name_already_on_users_machines、instances_share_nothing、sockets_live_in_the_data_directory_when_they_fit、long_homes_fall_back_to_a_short_per_user_directory、windows_uses_the_pipe_the_hub_would_pick_by_itself；platform/src/macos/bundle.rs: the_official_app_is_recognized_by_its_identifier |  |
| Z2 | 已验证 | 不适用 | platform/tests/mac_system_live.rs: preferences_are_shared_with_the_defaults_system；core/src/preferences.rs: earlier_users_skip_onboarding、capture_resumes_only_what_the_user_chose、the_interface_language_follows_the_system_until_chosen；core/src/config/tests.rs: a_file_from_the_installed_version_is_understood；面板位置同键同格式（app/src/panel/macos.rs:257–272）；verify-takeover.mjs：Swift 版写出的偏好与配置启动新版，不再引导、保持暂停，逐项设置都在 | 上次的设置页不接管（§4.1） |
| Z3 | 已验证 | 不适用 | core/src/hub/keys.rs: reads_what_the_swift_app_stored（Swift 写出的样本）、writes_what_the_swift_app_reads；core/src/hub/ready_sync/secrets_import.rs（4 项）；platform/tests/mac_system_live.rs: secrets_round_trip_through_the_login_keychain；platform/src/macos/secrets.rs 与 KeychainDeviceKeyStore、KeychainStore 的属性逐项相同；verify-takeover.mjs：设备密钥直接可用，不重新配对；0.3 存在钥匙串里的 API Key 由新版读出并交给 Hub（74b8f6b3）；全程没有钥匙串的提示 | ChatGPT 凭据的两项只有单元测试 |
| Z4 | 已验证 | 不适用 | core/tests/outbox_swift.rs（样本由 Swift 的代码写出）: a_new_outbox_is_structured_like_the_swift_one、what_the_swift_node_left_is_read_as_it_was_meant、an_outbox_taken_over_is_continued_and_delivered_completely；core outbox/tests/set_aside；目录名 remote-hubs/<指纹前 16 位>/outbox 与 outbox.unreadable-<秒> 两边相同 |  |
| Z5 | 已验证 | 不适用 | platform/tests/mac_screen_frames.rs: segments_written_by_the_swift_node_are_readable（样本 swift-segment.mp4）；core/src/perception/spool/tests.rs: index_lines_keep_the_format_already_on_disk、whatever_is_older_than_the_limit_is_removed、over_capacity_the_oldest_segments_go_first_and_the_index_stays、erasing_removes_the_records_in_range_and_every_segment_they_touch、segments_unknown_to_the_index_are_erased_by_the_time_they_were_written；等待识别的条目见 Z4 的样本 |  |
| Z6 | 已验证 | 不适用 | core/src/hub/supervisor.rs:446（--memory-dir，与 HubSupervisor.swift:341 相同；supervisor/tests.rs 核对了参数）；core/src/export/path.rs: existing_records_stay_valid（与 Swift 算出的标识逐字节相同）、the_target_id_follows_the_folder_not_the_way_it_is_written；core/src/export/tests.rs: a_second_export_changes_nothing_and_follows_the_hub_afterwards、edited_files_are_kept_until_the_user_agrees_and_their_version_is_saved_first、files_that_were_there_before_are_not_touched；verify-takeover.mjs：Swift 版导出过的文件夹，新版再导出时没有改动的文件不算冲突 |  |
| Z7 | 已验证 | 已验证 | mcp/tests/forward_hub.rs: an_agent_reaches_the_hub_whether_or_not_the_application_runs；mcp/src/forward.rs（6 项：按需启动、不取别的实例的令牌、远程 Hub、旧的参数与环境变量名）；core/src/hub/mcp_tokens.rs: granted_clients_get_one_token_and_a_lost_file_gets_a_new_one（0700 与 0600）、a_client_belongs_to_the_devices_its_tokens_were_issued_to；Windows：安装后的 amai-mcp 连上 Hub、列出 6 个工具；Windows 真机：mcp/tests/forward_hub.rs 通过（应用没有运行时由转发程序启动 Hub），mcp/src/forward.rs 的 6 项通过（含经远程 Hub） |  |
| Z8 | 已实现未验证 | 不适用 | scripts/node/verify-bundle-macos.sh --like（2026-12-27 对 Amai Dev.app：designated requirement 相同，Info.plist 的键相同）；scripts/node/bundle-macos.sh 的签名顺序与 scripts/bundle.sh 相同 | 缺：真机，用隔离的标识先装 Swift 版并授权，再换成新版，确认不用重新授权 |
| Z9 | 已验证 | 不适用 | 逐项读代码对照：发件箱的表与值、原始缓冲的索引与分段、钥匙串条目、config.json、偏好键、MCP 令牌、host-run 目录都是 Swift 能读的格式；outbox_swift.rs: a_new_outbox_is_structured_like_the_swift_one；keys.rs: writes_what_the_swift_app_reads；verify-takeover.mjs：换回 Swift 版后，新版改过的设置都认得，两边没有送出的记录各送达一次、没有缺口（60 批 75 个窗口、84 批 105 个窗口） | 换回带 rules-2 的 Hub（0.5.0）时，没有送出的 rules-3 记录留在设备上，再换到新版才送达（docs/node-migration.md §4） |

## 2.23 诊断与测试工具

| 编号 | macOS | Windows | 依据 | 说明与还缺的 |
|---|---|---|---|---|
| I1 | 已验证 | 已验证 | ui/src/mock（内容 normal、empty、large，断线、延迟、远程、引导，任意状态与失败）；ui/e2e/*.spec.ts：85 项，Chromium 与 WebKit 各一遍；appearance.spec.ts：三种语言、深浅色、两个平台、平常与最小的窗口逐步截图；另有约 820 项组件测试 | Swift 版走查是 41 项。菜单与面板由外壳的检查程序（amai-shell-demo）承担 |
| I2 | 已验证 | 已验证 | app/src/verify.rs: only_a_test_instance_that_was_asked_can_be_verified、requests_are_read_as_the_script_writes_them、a_call_gets_the_same_answer_a_page_gets；scripts/node/{verify-instance,instance-client}.mjs；全新安装：macOS（2ff912a0）与 Windows通过；Windows 的升级通过（win-setup.txt、win-update.txt）；verify-takeover.mjs（带着 Swift 版的数据、偏好与没有送出的记录，对 452baba 的 38 项、对集成分支上的 Swift 版 36 项）；verify-legacy-data.mjs（只有 v0.2 数据：不接管、不改动，7 项） | 合成的批次由 amai-node-probe 喂给 |
| I3 | 已验证 | 已验证 | E23 用 Rust 的 amai-node-probe 做完，38/38 项通过；probe/src 的单元测试；probe/tests/hub_check.rs；Windows 真机：`probe hub-check` 24 项（配对、上传、删除、断线、崩溃）与 `e2e-node` 15 项通过（12-27） | E23 的脚本本身只在 macOS 上跑过 |
| I4 | 已验证 | 已验证 | probe/src/bench；docs/benchmark.md §7.13：两个 Node 跑全部合成场景，1,194 次采集逐次相同，50/63 项指标完全相同，其余随识别的文字与图像体积变化；同样的场景在 Windows 上跑过一遍 | 没有对照耗时与资源（要在空闲的机器上做）；真实的 Windows 桌面与应用没有评测 |

## 2.24 助手：与 Amai Agent 的连接

| 编号 | macOS | Windows | 依据 | 说明与还缺的 |
|---|---|---|---|---|
| P1 | 未开始 | 未开始 |  |  |
| P2 | 未开始 | 未开始 |  |  |
| P3 | 未开始 | 未开始 |  |  |
| P4 | 未开始 | 未开始 |  |  |
| P5 | 未开始 | 未开始 |  |  |
| P6 | 未开始 | 未开始 |  |  |
| P7 | 未开始 | 未开始 |  |  |

## 2.25 设备操控

| 编号 | macOS | Windows | 依据 | 说明与还缺的 |
|---|---|---|---|---|
| P8 | 未开始 | 未开始 |  |  |
| P9 | 未开始 | 未开始 |  |  |
| P10 | 未开始 | 未开始 |  |  |
| P11 | 未开始 | 未开始 |  |  |
| P12 | 未开始 | 未开始 |  |  |
| P13 | 未开始 | 未开始 |  |  |
