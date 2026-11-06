@{
    SchemaVersion = 2
    Actions = @{
        hello = @{
            Use = 'Script'
            With = @{
                File = './scripts/hello.ps1'
                Args = @('configured')
            }
        }
    }
}
