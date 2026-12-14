# 골드노트 GOLDNOTE

금은방용 시세·견적·매입·재고·장부 웹앱 (베타).

- 회원가입한 매장마다 자기 데이터만 보여요 (Supabase RLS).
- 관리자는 회원 목록·기간·정지·탈퇴만 관리하고, 회원이 허락한 경우에만 회원 화면을 열람해요.
- `server/supabase_setup.sql`: 데이터베이스 설정, `server/edge-notify`: 열람 요청 알림 메일 함수.
- `config.js`의 키는 공개용(publishable) 키예요. 비밀 키는 저장소에 두지 않아요.
