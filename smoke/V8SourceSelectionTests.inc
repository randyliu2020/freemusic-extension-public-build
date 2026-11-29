        [self test:@"v8_source_selection_survives_failed_activation_and_restart" body:^NSDictionary *{
            __block FMXManager *manager;__block NSURL *directory;
            Main(^{manager=[(id)NSClassFromString(@"FMXManager") shared];[manager disable];directory=manager.directory;});
            NSString *good=@"lx.on('request',()=>Promise.resolve('https://fixture.invalid/source'));lx.send('inited',{sources:{tx:{type:'music',actions:['musicUrl'],qualitys:['128k']}}});";
            NSString *bad=@"throw new Error('authored initialization failure');";
            Check([good writeToURL:[directory URLByAppendingPathComponent:@"V8Saved.js"] atomically:YES encoding:NSUTF8StringEncoding error:nil],@"Write authored working source");
            Check([bad writeToURL:[directory URLByAppendingPathComponent:@"V8Failed.js"] atomically:YES encoding:NSUTF8StringEncoding error:nil],@"Write authored failing source");
            Main(^{[manager activate:@{@"file":@"V8Saved.js",@"name":@"V8 saved fixture"}];});
            Check(Until(^BOOL{return manager.runtime.manifest && [manager.selectedFile isEqual:@"V8Saved.js"];},5),@"Working source activates through production manager");
            Main(^{Check([[NSUserDefaults.standardUserDefaults stringForKey:@"FMX.selectedSource"] isEqual:@"V8Saved.js"] && ![NSUserDefaults.standardUserDefaults boolForKey:@"FMX.sourceActivationPending"],@"Successful source commits choice and removes interruption marker");[manager activate:@{@"file":@"V8Failed.js",@"name":@"V8 failed fixture"}];});
            Check(Until(^BOOL{return !manager.runtime && [manager.status containsString:@"初始化失败"];},5),@"Actual JavaScript initialization failure is reported");
            Main(^{Check(!manager.selectedFile && [[NSUserDefaults.standardUserDefaults stringForKey:@"FMX.selectedSource"] isEqual:@"V8Saved.js"] && [NSUserDefaults.standardUserDefaults boolForKey:@"FMX.sourceActivationPending"],@"Failure preserves old saved source without a false active checkmark");[manager restoreSavedSource];Check(!manager.runtime && [manager.status containsString:@"上次音源启用未完成"],@"Restart path avoids automatically re-evaluating an interrupted source");[manager activate:@{@"file":@"V8Saved.js",@"name":@"V8 saved fixture"}];});
            Check(Until(^BOOL{return manager.runtime.manifest && [manager.selectedFile isEqual:@"V8Saved.js"];},5),@"Explicit source selection recovers after failure");
            Main(^{[manager retireRuntime];Check([[NSUserDefaults.standardUserDefaults stringForKey:@"FMX.selectedSource"] isEqual:@"V8Saved.js"],@"Internal runtime retirement does not mean user disabled it");[manager restoreSavedSource];});
            Check(Until(^BOOL{return manager.runtime.manifest && [manager.selectedFile isEqual:@"V8Saved.js"];},5),@"Normal restart path restores the durable source choice");
            Main(^{[manager retireRuntime];});
            Check([NSFileManager.defaultManager removeItemAtURL:[directory URLByAppendingPathComponent:@"V8Saved.js"] error:nil],@"Simulate missing source file");
            Main(^{[manager restoreSavedSource];Check(!manager.runtime && [[NSUserDefaults.standardUserDefaults stringForKey:@"FMX.selectedSource"] isEqual:@"V8Saved.js"] && [manager.status containsString:@"文件暂不可用"],@"Missing file does not silently erase saved preference");[manager disable];Check(![NSUserDefaults.standardUserDefaults objectForKey:@"FMX.selectedSource"] && ![NSUserDefaults.standardUserDefaults objectForKey:@"FMX.sourceActivationPending"],@"Only explicit disable forgets choice and pending marker");});
            return @{@"production_manager":@YES,@"actual_javascript_failure":@YES,@"saved_source_preserved":@YES,@"interrupted_auto_retry_blocked":@YES,@"normal_restart_restored":@YES,@"missing_file_preserved":@YES,@"explicit_disable_clears":@YES};
        }];
        [self test:@"v8_rapid_source_switch_commits_only_last_successful_runtime" body:^NSDictionary *{
            __block FMXManager *manager;__block NSURL *directory;
            Main(^{manager=[(id)NSClassFromString(@"FMXManager") shared];[manager disable];directory=manager.directory;});
            NSString *inited=@"lx.send('inited',{sources:{tx:{type:'music',actions:['musicUrl'],qualitys:['128k']}}});";
            NSString *slow=[@"lx.on('request',()=>Promise.resolve('https://fixture.invalid/slow'));setTimeout(()=>{" stringByAppendingFormat:@"%@},8000);",inited];
            NSString *fast=[@"lx.on('request',()=>Promise.resolve('https://fixture.invalid/fast'));" stringByAppendingString:inited];
            Check([slow writeToURL:[directory URLByAppendingPathComponent:@"V8Slow.js"] atomically:YES encoding:NSUTF8StringEncoding error:nil] && [fast writeToURL:[directory URLByAppendingPathComponent:@"V8Fast.js"] atomically:YES encoding:NSUTF8StringEncoding error:nil],@"Write delayed and immediate authored fixtures");
            Main(^{[manager refreshFiles];});
            Check(Until(^BOOL{
                if (!manager.files.count) return NO;
                NSArray *names=[manager.files valueForKey:@"file"];
                return [names containsObject:@"V8Slow.js"] && [names containsObject:@"V8Fast.js"];
            },5),@"Both fixture files are present before activating or deleting by row");
            __block LXSourceRuntime *slowRuntime=nil;
            Main(^{[manager activate:@{@"file":@"V8Slow.js",@"name":@"Slow fixture"}];});
            Check(Until(^BOOL{
                LXSourceRuntime *runtime=manager.runtime;
                if (![manager.loadingFile isEqual:@"V8Slow.js"] || !runtime || runtime.manifest ||
                    ![SmokeRuntimeResources(runtime)[@"timers"] unsignedIntegerValue]) return NO;
                slowRuntime=runtime; return YES;
            },5),@"The actual slow runtime starts its timer before the replacement begins");
            Main(^{[manager activate:@{@"file":@"V8Fast.js",@"name":@"Fast fixture"}];});
            Check(Until(^BOOL{
                return manager.runtime.manifest && [manager.selectedFile isEqual:@"V8Fast.js"] &&
                       [SmokeRuntimeResources(slowRuntime)[@"invalidated"] boolValue];
            },5),@"Last successful source initializes and really retires the previous worker");
            Main(^{
                Check([[NSUserDefaults.standardUserDefaults stringForKey:@"FMX.selectedSource"] isEqual:@"V8Fast.js"] &&
                      ![NSUserDefaults.standardUserDefaults boolForKey:@"FMX.sourceActivationPending"],@"Retired runtime cannot overwrite the persisted last selection");
                NSUInteger index=[manager.files indexOfObjectPassingTest:^BOOL(NSDictionary *file,NSUInteger idx,BOOL *stop){return [file[@"file"] isEqual:@"V8Slow.js"];}];
                Check(manager.files.count && index!=NSNotFound,@"Pending source has a concrete catalogue row");
                [manager activate:@{@"file":@"V8Slow.js",@"name":@"Slow fixture"}];
                Check([manager.loadingFile isEqual:@"V8Slow.js"] && !manager.selectedFile,@"Initializing source is tracked separately from active checkmark");
                UITableViewController *panel=[[(id)NSClassFromString(@"FMXPanel") alloc] initWithStyle:UITableViewStyleInsetGrouped];
                [(id)panel tableView:panel.tableView commitEditingStyle:UITableViewCellEditingStyleDelete forRowAtIndexPath:[NSIndexPath indexPathForRow:index+1 inSection:1]];
                Check(!manager.runtime&&!manager.loadingFile&&!manager.selectedFile,@"Deleting an initializing source retires it immediately");
            });
            __block dispatch_queue_t drain; Main(^{drain=[manager valueForKey:@"sourceIO"];}); dispatch_sync(drain,^{});
            Main(^{Check(!manager.runtime && [[NSUserDefaults.standardUserDefaults stringForKey:@"FMX.selectedSource"] isEqual:@"V8Fast.js"] && [NSUserDefaults.standardUserDefaults boolForKey:@"FMX.sourceActivationPending"] && ![NSFileManager.defaultManager fileExistsAtPath:[directory URLByAppendingPathComponent:@"V8Slow.js"].path],@"Deleting pending source prevents late activation and preserves the different last working choice");[manager disable];});
            return @{@"real_runtime_retirement":@YES,@"late_initialization_cannot_commit":@YES,@"deleting_initializing_source_cancels_runtime":@YES,@"deleting_pending_preserves_previous_choice":@YES};
        }];
        [self test:@"deleting_saved_source_while_replacement_is_read_does_not_clear_new_cache" body:^NSDictionary *{
            __block FMXManager *manager; __block NSURL *directory; __block dispatch_queue_t queue;
            Main(^{manager=[(id)NSClassFromString(@"FMXManager") shared]; [manager disable];directory=manager.directory;queue=[manager valueForKey:@"sourceIO"];});
            NSURL *a=[directory URLByAppendingPathComponent:@"V14DeleteSavedA.js"];
            NSURL *b=[directory URLByAppendingPathComponent:@"V14KeepPendingB.js"];
            NSDictionary *sourceA=@{@"file":a.lastPathComponent,@"name":@"Saved A"};
            NSDictionary *sourceB=@{@"file":b.lastPathComponent,@"name":@"Replacing B"};
            NSString *script=@"lx.on('request',()=>Promise.resolve('https://fixture.invalid/local'));lx.send('inited',{sources:{tx:{type:'music',actions:['musicUrl'],qualitys:['128k']}}});";
            dispatch_semaphore_t entered=dispatch_semaphore_create(0), release=dispatch_semaphore_create(0);
            __block BOOL expired=NO;
            @try {
                Check([script writeToURL:a atomically:YES encoding:NSUTF8StringEncoding error:nil] &&
                      [script writeToURL:b atomically:YES encoding:NSUTF8StringEncoding error:nil],@"Write two independent authored sources");
                Main(^{[manager refreshFiles];[manager activate:sourceA];});
                Check(Until(^BOOL{
                    NSArray *names=[manager.files valueForKey:@"file"];
                    return names.count && [names containsObject:a.lastPathComponent] && [names containsObject:b.lastPathComponent] &&
                           manager.runtime.manifest && [manager.selectedFile isEqual:a.lastPathComponent];
                },5),@"Saved source A and selectable files are ready before the race");
                dispatch_async(queue,^{
                    dispatch_semaphore_signal(entered);
                    expired=dispatch_semaphore_wait(release,dispatch_time(DISPATCH_TIME_NOW,8*NSEC_PER_SEC))!=0;
                });
                @try {
                    Check(dispatch_semaphore_wait(entered,dispatch_time(DISPATCH_TIME_NOW,5*NSEC_PER_SEC))==0,@"Hold B before its source read");
                    Main(^{
                        [manager activate:sourceB];
                        Check([manager.loadingFile isEqual:b.lastPathComponent] && !manager.runtime,@"B is selected, but its read has not started");
                        NSArray *names=[manager.files valueForKey:@"file"];
                        NSUInteger row=[names indexOfObject:a.lastPathComponent];
                        Check(names.count && row!=NSNotFound,@"Saved source A has a catalogue row");
                        UITableViewController *panel=[[(id)NSClassFromString(@"FMXPanel") alloc] initWithStyle:UITableViewStyleInsetGrouped];
                        [(id)panel tableView:panel.tableView commitEditingStyle:UITableViewCellEditingStyleDelete forRowAtIndexPath:[NSIndexPath indexPathForRow:row+1 inSection:1]];
                        Check([manager.loadingFile isEqual:b.lastPathComponent] &&
                              [NSUserDefaults.standardUserDefaults boolForKey:@"FMX.sourceActivationPending"] &&
                              ![NSUserDefaults.standardUserDefaults objectForKey:@"FMX.selectedSource"],
                              @"Deleting old A cannot remove B's in-progress activation guard");
                    });
                } @finally { dispatch_semaphore_signal(release); }
                dispatch_sync(queue,^{});
                Check(!expired && Until(^BOOL{return manager.runtime.manifest && [manager.selectedFile isEqual:b.lastPathComponent];},5),@"B finishes its real source activation");
                Main(^{
                    FMReplayCache *cache=[(id)NSClassFromString(@"FMReplayCache") sharedCache];
                    NSString *key=[cache keyForNamespace:manager.replayNamespace platform:@"tx" trackID:@"authored-cache-key" quality:@"128k"];
                    NSURL *address=[NSURL URLWithString:@"https://fixture.invalid/authored-address"];
                    Check(key && [cache isCurrentKey:key],@"B's published replay namespace is still the active underlying cache");
                    [cache saveAddress:address forKey:key];
                    Check([[cache addressForKey:key] isEqual:address],@"New source can really write and read its own cache after A is deleted");
                });
                return @{@"source_io_gate_expired":@(expired),@"pending_guard_preserved":@YES,@"new_cache_round_trip":@YES};
            } @finally {
                Main(^{[manager disable];});
                for(NSURL *file in @[a,b]) [NSFileManager.defaultManager removeItemAtURL:file error:nil];
                Main(^{[manager refreshFiles];});
            }
        }];
