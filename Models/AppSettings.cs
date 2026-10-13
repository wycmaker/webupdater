namespace website.updater.Models
{
    public class AppSettings
    {
        /// <summary>
        /// 應用程式集區設定
        /// </summary>
        public List<AppSetting> AppSetting { get; set; } = [];

        /// <summary>
        /// NextJS 專案設定
        /// </summary>
        public List<NextJSProjectSetting> NextJSProjects { get; set; } = [];

        /// <summary>
        /// pm2 可執行檔路徑
        /// </summary>
        public string Pm2Path { get; set; } = "pm2";

        /// <summary>
        /// node.exe 所在目錄（IIS 環境通常無法從 PATH 找到 node，需明確指定）
        /// </summary>
        public string NodePath { get; set; } = string.Empty;

        /// <summary>
        /// 資料庫連接字串設定
        /// </summary>
        public Dictionary<string, string> ConnectionStrings { get; set; } = new();

        /// <summary>
        /// 預設資料庫連接字串名稱
        /// </summary>
        public string DefaultConnectionStringName { get; set; } = "Default";
    }
}
