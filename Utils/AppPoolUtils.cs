using Microsoft.Web.Administration;
using System.Diagnostics;
using website.updater.Models;

namespace website.updater.Utils
{
    public static class AppPoolUtils
    {
        private static readonly TimeSpan DefaultStateTimeout = TimeSpan.FromSeconds(60);
        private static readonly TimeSpan StatePollInterval = TimeSpan.FromMilliseconds(500);

        /// <summary>
        ///  檢查應用程式集區名稱並返回設定資訊
        /// </summary>
        /// <param name="appSettings">應用程式相關設定</param>
        /// <param name="appPoolName">應用程式應用程式集區名稱</param>
        /// <returns>AppSetting 物件，如果找不到則返回 null</returns>
        public static AppSetting? GetAppSetting(AppSettings appSettings, string appPoolName)
        {
            return appSettings.AppSetting.FirstOrDefault(r => r.AppName == appPoolName);
        }

        /// <summary>
        /// 備份目錄
        /// </summary>
        /// <param name="sourcePath">來源路徑</param>
        /// <param name="backupBasePath">備份基礎路徑</param>
        /// <param name="appName">應用程式名稱</param>
        /// <param name="excludeItems">要排除的項目列表</param>
        public static void BackupDirectory(string sourcePath, string backupBasePath, string appName, List<string>? excludeItems = null)
        {
            DirectoryUtils.BackupDirectory(sourcePath, backupBasePath, appName, excludeItems);
        }

        /// <summary>
        /// 清除專案目錄
        /// </summary>
        /// <param name="targetPath">目標路徑</param>
        /// <param name="excludeItems">要排除的項目列表</param>
        public static void ClearProjectDirectory(string targetPath, List<string>? excludeItems = null)
        {
            DirectoryUtils.ClearDirectory(targetPath, excludeItems);
        }

        /// <summary>
        /// 依應用程式集區名稱取得應用程式集區物件
        /// </summary>
        /// <param name="appPoolName">應用程式集區名稱</param>
        /// <returns>應用程式集區物件，找不到時為 null</returns>
        public static ApplicationPool? GetAppPoolByName(string appPoolName)
        {
            using ServerManager serverManager = new();
            return serverManager.ApplicationPools[appPoolName];
        }

        /// <summary>
        /// 取得應用程式集區目前的執行狀態（每次都重新向 IIS 查詢）
        /// </summary>
        /// <param name="appPoolName">應用程式集區名稱</param>
        /// <returns>目前狀態</returns>
        /// <exception cref="InvalidOperationException">找不到應用程式集區</exception>
        public static ObjectState GetAppPoolState(string appPoolName)
        {
            using ServerManager serverManager = new();
            var appPool = serverManager.ApplicationPools[appPoolName]
                ?? throw new InvalidOperationException($"找不到名為 {appPoolName} 的應用程式集區。");
            return appPool.State;
        }

        /// <summary>
        /// 執行應用程式集區操作（不進行驗證，用於內部調用），並等待集區進入目標狀態。
        /// 若集區已處於目標狀態則略過操作；若集區正在轉換至相反狀態，會先等待轉換完成再執行操作。
        /// </summary>
        /// <param name="appPool">應用程式集區物件</param>
        /// <param name="action">要執行的操作</param>
        /// <param name="targetState">操作完成後預期的狀態</param>
        /// <param name="timeout">整個操作（含等待）的逾時時間（預設 60 秒）</param>
        /// <returns>最終狀態</returns>
        /// <exception cref="TimeoutException">超過逾時時間仍未進入目標狀態</exception>
        public static ObjectState ExecuteAppPoolAction(ApplicationPool appPool, Action<ApplicationPool> action, ObjectState targetState, TimeSpan? timeout = null)
        {
            var appPoolName = appPool.Name;
            var waitTimeout = timeout ?? DefaultStateTimeout;
            var stopwatch = Stopwatch.StartNew();
            var actionInvoked = false;

            while (true)
            {
                var currentState = GetAppPoolState(appPoolName);
                if (currentState == targetState)
                {
                    return currentState;
                }

                // 集區在 Starting/Stopping 時呼叫 Start()/Stop() 會被 IIS 拒絕，需等待轉換完成
                if (!actionInvoked && !IsTransitionalState(currentState))
                {
                    try
                    {
                        using ServerManager serverManager = new();
                        var livePool = serverManager.ApplicationPools[appPoolName]
                            ?? throw new InvalidOperationException($"找不到名為 {appPoolName} 的應用程式集區。");
                        action(livePool);
                    }
                    catch (Exception) when (IsProgressingTo(GetAppPoolState(appPoolName), targetState))
                    {
                        // 查詢狀態與執行操作之間，集區可能已被其他程序改變狀態；只要已在前往目標狀態就繼續等待
                    }

                    actionInvoked = true;
                    continue;
                }

                if (stopwatch.Elapsed >= waitTimeout)
                {
                    throw new TimeoutException($"應用程式集區 {appPoolName} 在 {waitTimeout.TotalSeconds} 秒內未進入 {targetState} 狀態（目前狀態：{currentState}）");
                }

                Thread.Sleep(StatePollInterval);
            }
        }

        private static bool IsTransitionalState(ObjectState state)
        {
            return state == ObjectState.Starting || state == ObjectState.Stopping;
        }

        private static bool IsProgressingTo(ObjectState currentState, ObjectState targetState)
        {
            return currentState == targetState ||
                (currentState == ObjectState.Stopping && targetState == ObjectState.Stopped) ||
                (currentState == ObjectState.Starting && targetState == ObjectState.Started);
        }
    }
}
